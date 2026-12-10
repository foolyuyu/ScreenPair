import AppKit
import Carbon
import ScreenPairCore

/// Only a completed system application switch may recall an already-open window.
/// Inspect virtual key codes and modifier flags; the switcher never needs typed text.
struct ApplicationSwitchGesture {
    private var origin: pid_t?

    mutating func receive(_ type: CGEventType, event: CGEvent, frontmost: () -> pid_t?) -> pid_t? {
        let command = event.flags.contains(.maskCommand)
        if type == .flagsChanged {
            guard !command else { return nil }
            defer { origin = nil }
            return origin
        }
        guard type == .keyDown else { return nil }
        guard command else { origin = nil; return nil }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if key == kVK_Escape { origin = nil }
        if key == kVK_Tab, event.flags.intersection([.maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty,
           origin == nil, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            origin = frontmost()
        }
        return nil
    }
}

/// The initiating display stays with the action while its UI is being created.
/// CGEvent coordinates use the same global, upper-left origin as CGDisplayBounds and Accessibility.
struct DisplayClick {
    let display: CGDirectDisplayID
    let point: CGPoint
    let timestamp: TimeInterval
    let pid: pid_t
    let button: Int
    let count: Int
    let flags: CGEventFlags
    var dockItem: DockItem? = nil
}

final class InteractionDisplay {
    var inputBegan: ((DisplayClick) -> Void)?
    var began: ((DisplayClick) -> Bool)? // Native menus allow press–drag–release selection.
    var completed: ((DisplayClick) -> Void)?
    var cancelled: ((DisplayClick) -> Void)?
    var interrupted: (() -> Void)?
    var frontmostPID: () -> pid_t? = { nil }
    var keyboardCommand: ((pid_t, CGDirectDisplayID, TimeInterval) -> Void)?
    var screenshotKey: ((Int, CGEventFlags) -> Void)?
    var switchedApplication: ((pid_t, TimeInterval, CGDirectDisplayID) -> Void)?
    private final class Press {
        let click: DisplayClick
        var gesture: ClickGesture
        var menu = false
        init(_ click: DisplayClick) { self.click = click; gesture = ClickGesture(at: click.point) }
    }
    private var pending: Press?
    private var epoch = 0
    private var desktopSince: TimeInterval = 0
    private let pointer: () -> CGPoint?
    private var watchesCommands = false
    private var watchesScreenshots = false
    private var watchesSwitcher = false
    private var switchGesture = ApplicationSwitchGesture()
    private var global: Any?
    private var local: Any?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var dock: NSRunningApplication?

    init(pointer: @escaping () -> CGPoint? = { CGEvent(source: nil)?.location }) {
        self.pointer = pointer
    }

    var screen: NSScreen? { screen(at: .infinity) }

    func screen(at time: TimeInterval, eventPoint: CGPoint? = nil) -> NSScreen? {
        guard time >= desktopSince, let point = eventPoint ?? pointer() else { return nil }
        let screens = NSScreen.screens
        guard let id = DisplayTopology.read(screens).display(at: point) else { return nil }
        return screens.first { displayID($0) == id }
    }

    func topologyChanged() {
        interrupt()
        desktopSince = ProcessInfo.processInfo.systemUptime
    }

    func start(watchingSwitcher: Bool = false, watchingCommands: Bool = false, watchingScreenshots: Bool = false) {
        if watchesSwitcher != watchingSwitcher || watchesCommands != watchingCommands || watchesScreenshots != watchingScreenshots {
            stop()
            watchesSwitcher = watchingSwitcher
            watchesScreenshots = watchingScreenshots
            watchesCommands = watchingCommands
        }
        guard tap == nil && global == nil && local == nil else { return }
        var types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp,
                                    .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if watchesSwitcher || watchesCommands || watchesScreenshots { types.append(.keyDown) }
        if watchesSwitcher { types.append(.flagsChanged) }
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        // A passive tap also sees tracking loops in the Dock and system menu bar.
        // Use normal AppKit monitors if the OS does not allow the tap.
        if CGPreflightListenEventAccess() || AXIsProcessTrusted() {
            tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                    eventsOfInterest: mask, callback: { _, type, event, context in
                if let context {
                    let owner = Unmanaged<InteractionDisplay>.fromOpaque(context).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        owner.interrupt()
                        if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    } else {
                        owner.receive(type, event: event, deferred: true)
                    }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        }
        if let tap {
            source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        } else {
            var mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp,
                                                .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            if watchesSwitcher || watchesCommands || watchesScreenshots { mask.insert(.keyDown) }
            if watchesSwitcher { mask.insert(.flagsChanged) }
            global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] in self?.receive($0) }
            local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] in self?.receive($0); return $0 }
        }
    }

    func stop() {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        global = nil; local = nil; source = nil; tap = nil
        interrupt()
    }

    private func interrupt() {
        epoch &+= 1
        pending = nil
        switchGesture = ApplicationSwitchGesture()
        interrupted?()
    }

    // Capture transient Dock controls in the input callback. Resolve application windows later.
    private func route(deferred: Bool, _ work: @escaping () -> Void) {
        guard deferred else { work(); return }
        let current = epoch
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak self] in
            if self?.epoch == current { work() }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func receive(_ event: NSEvent) {
        if let cg = event.cgEvent { receive(cg.type, event: cg, deferred: true) }
    }

    func receive(_ type: CGEventType, event: CGEvent, deferred: Bool = false) {
        switch type {
        case .keyDown, .flagsChanged:
            if type == .keyDown, watchesScreenshots, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                screenshotKey?(Int(event.getIntegerValueField(.keyboardEventKeycode)), event.flags)
            }
            if type == .keyDown, watchesCommands, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
                let shortcut = !event.flags.intersection([.maskCommand, .maskControl]).isEmpty
                if (shortcut && key != kVK_Tab) || key == kVK_Return || key == kVK_ANSI_KeypadEnter {
                    let time = Double(event.timestamp) / 1e9
                    if let screen = screen(at: time, eventPoint: event.location),
                       let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                        let display = displayID(screen)
                        route(deferred: deferred) { [weak self] in self?.keyboardCommand?(pid, display, time) }
                    }
                }
            }
            if watchesSwitcher, let origin = switchGesture.receive(type, event: event, frontmost: frontmostPID) {
                let time = Double(event.timestamp) / 1e9
                if let screen = screen(at: time, eventPoint: event.location) {
                    let display = displayID(screen)
                    route(deferred: deferred) { [weak self] in self?.switchedApplication?(origin, time, display) }
                }
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let point = event.location
            switchGesture = ApplicationSwitchGesture()
            if let previous = pending { route(deferred: deferred) { self.cancelled?(previous.click) } }
            pending = nil
            guard let screen = DisplayTopology.screens.first(where: { CGDisplayBounds(displayID($0)).contains(point) }) else { return }
            var click = DisplayClick(display: displayID(screen), point: point, timestamp: Double(event.timestamp) / 1e9,
                                     pid: pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID)),
                                     button: Int(event.getIntegerValueField(.mouseEventButtonNumber)),
                                     count: Int(event.getIntegerValueField(.mouseEventClickState)), flags: event.flags)
            if type == .leftMouseDown, click.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift]).isEmpty {
                if dock?.isTerminated != false { dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first }
                let bounds = CGDisplayBounds(click.display)
                let edge = min(point.x - bounds.minX, bounds.maxX - point.x, bounds.maxY - point.y)
                if let dockPID = dock?.processIdentifier, click.pid == dockPID || edge <= 150 {
                    click.dockItem = dockItemAtPress(point, dockPID: dockPID, eventPID: click.pid)
                }
            }
            let press = Press(click)
            pending = press
            inputBegan?(click)
            route(deferred: deferred) { press.menu = self.began?(click) ?? false }
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let point = event.location
            guard let press = pending, !press.gesture.dragged,
                  press.click.button == Int(event.getIntegerValueField(.mouseEventButtonNumber)) else { return }
            press.gesture.track(point, controlFrame: press.click.dockItem?.frame)
            if press.gesture.dragged {
                route(deferred: deferred) { if !press.menu { self.cancelled?(press.click) } }
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let p = pending, p.click.button == Int(event.getIntegerValueField(.mouseEventButtonNumber)) else { return }
            pending = nil
            let dockItem = p.click.dockItem
            let modified = dockItem != nil && !event.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift]).isEmpty
            let held = Double(event.timestamp) / 1e9 - p.click.timestamp >= NSEvent.doubleClickInterval
            let showingMenu = held && dockItem.map {
                attribute($0.element, kAXShownMenuUIElementAttribute) != nil ||
                    (attribute($0.element, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains { attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }
            } == true
            let qualifies = !showingMenu && p.gesture.qualifies(at: event.location, modified: modified, controlFrame: dockItem?.frame)
            route(deferred: deferred) {
                guard qualifies || p.menu else { self.cancelled?(p.click); return }
                self.completed?(p.click)
            }
        default: break
        }
    }
}
