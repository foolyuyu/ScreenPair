import AppKit
import ScreenPairCore

/// One source of display identity for mouse-triggered results and subsequent keyboard commands.
/// CGEvent coordinates use the same global, upper-left origin as CGDisplayBounds and Accessibility.
struct DisplayClick {
    let display: CGDirectDisplayID
    let point: CGPoint
    let timestamp: TimeInterval
    let pid: pid_t
    let button: Int
    let count: Int
    let flags: CGEventFlags
}

final class InteractionDisplay {
    var inputBegan: ((DisplayClick) -> Void)?
    var began: ((DisplayClick) -> Bool)? // Native menus allow press–drag–release selection.
    var completed: ((DisplayClick) -> Void)?
    var cancelled: ((DisplayClick) -> Void)?
    var interrupted: (() -> Void)?
    private final class Press {
        let click: DisplayClick
        var gesture: ClickGesture
        var menu = false
        init(_ click: DisplayClick) { self.click = click; gesture = ClickGesture(at: click.point) }
    }
    private var pending: Press?
    private var epoch = 0
    private var desktopSince: TimeInterval = 0
    private var memory = ClickDisplayMemory()
    private var global: Any?
    private var local: Any?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    var screen: NSScreen? { screen(at: .infinity) }

    func screen(at time: TimeInterval) -> NSScreen? {
        guard time >= desktopSince else { return nil }
        let screens = DisplayTopology.screens
        return resolve(in: screens, pointer: NSEvent.mouseLocation, at: time)
    }

    func resolve(in screens: [NSScreen], pointer: CGPoint, at time: TimeInterval = .infinity) -> NSScreen? {
        // A menu action can fire during event tracking, before its mouse-up is dispatched.
        let pointerScreen = screens.first(where: { NSMouseInRect(pointer, $0.frame, false) })
        let tracking = pending.flatMap { $0.click.timestamp <= time && ($0.menu || !$0.gesture.dragged) ? $0.click.display : nil }
        let target = memory.target(available: screens.map(displayID), tracking: tracking, pointer: pointerScreen.map(displayID), at: time)
        return screens.first(where: { displayID($0) == target })
    }

    @discardableResult func confirmMenuClick(_ event: NSEvent?) -> NSScreen? {
        guard let event, [.leftMouseDown, .leftMouseUp, .rightMouseUp].contains(event.type),
              ProcessInfo.processInfo.systemUptime - event.timestamp < 0.5,
              let point = event.cgEvent?.location,
              let screen = DisplayTopology.screens.first(where: { CGDisplayBounds(displayID($0)).contains(point) }) else { return nil }
        memory.remember(displayID(screen), at: event.timestamp)
        return screen
    }

    func invalidate(displays: [CGDirectDisplayID]) {
        interrupt()
        desktopSince = ProcessInfo.processInfo.systemUptime
        memory.reconcile(displays)
    }

    func start() {
        guard tap == nil && global == nil && local == nil else { return }
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp,
                                    .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        // A passive mouse-only tap also sees tracking loops in the Dock and system menu bar.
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
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp,
                                                .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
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
        interrupted?()
    }

    // Capture coordinates and the event timestamp in the input callback. Only work that
    // can block on another application's AX server is deferred to the common run-loop modes.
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
        let point = event.location
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if let previous = pending { route(deferred: deferred) { self.cancelled?(previous.click) } }
            pending = nil
            guard let screen = DisplayTopology.screens.first(where: { CGDisplayBounds(displayID($0)).contains(point) }) else { return }
            let click = DisplayClick(display: displayID(screen), point: point, timestamp: Double(event.timestamp) / 1e9,
                                     pid: pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID)),
                                     button: Int(event.getIntegerValueField(.mouseEventButtonNumber)),
                                     count: Int(event.getIntegerValueField(.mouseEventClickState)), flags: event.flags)
            let press = Press(click)
            pending = press
            inputBegan?(click)
            route(deferred: deferred) { press.menu = self.began?(click) ?? false }
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard let press = pending, !press.gesture.dragged,
                  press.click.button == Int(event.getIntegerValueField(.mouseEventButtonNumber)) else { return }
            press.gesture.track(point)
            if press.gesture.dragged {
                route(deferred: deferred) { if !press.menu { self.cancelled?(press.click) } }
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let p = pending, p.click.button == Int(event.getIntegerValueField(.mouseEventButtonNumber)) else { return }
            pending = nil
            let qualifies = p.gesture.qualifies(at: point, modified: false)
            let time = Double(event.timestamp) / 1e9
            if qualifies { memory.remember(p.click.display, at: time) }
            route(deferred: deferred) {
                guard qualifies || p.menu else { self.cancelled?(p.click); return }
                if !qualifies { self.memory.remember(p.click.display, at: time) }
                self.completed?(p.click)
            }
        default: break
        }
    }
}
