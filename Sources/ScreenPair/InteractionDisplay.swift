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
    var began: ((DisplayClick) -> Bool)? // Native menus allow press–drag–release selection.
    var completed: ((DisplayClick) -> Void)?
    var cancelled: (() -> Void)?
    private var pending: (click: DisplayClick, gesture: ClickGesture, menu: Bool)?
    private var memory = ClickDisplayMemory()
    private var global: Any?
    private var local: Any?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    var screen: NSScreen? {
        let screens = NSScreen.screens
        return resolve(in: screens, pointer: NSEvent.mouseLocation)
    }

    func resolve(in screens: [NSScreen], pointer: CGPoint) -> NSScreen? {
        // A menu action can fire during event tracking, before its mouse-up is dispatched.
        let pointerScreen = screens.first(where: { NSMouseInRect(pointer, $0.frame, false) })
        let tracking = pending.flatMap { $0.menu || !$0.gesture.dragged ? $0.click.display : nil }
        let target = memory.target(available: screens.map(displayID), tracking: tracking, pointer: pointerScreen.map(displayID))
        return screens.first(where: { displayID($0) == target })
    }

    func confirmMenuClick(_ event: NSEvent?) {
        guard let event, [.leftMouseDown, .leftMouseUp, .rightMouseUp].contains(event.type),
              ProcessInfo.processInfo.systemUptime - event.timestamp < 0.5,
              let point = event.cgEvent?.location,
              let screen = NSScreen.screens.first(where: { CGDisplayBounds(displayID($0)).contains(point) }) else { return }
        memory.remember(displayID(screen))
    }

    func invalidate(displays: [CGDirectDisplayID]) {
        pending = nil
        memory.reconcile(displays)
        cancelled?()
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
                        owner.pending = nil
                        owner.cancelled?()
                        if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    } else {
                        // Leave the tap immediately; AX clients can be slow to answer.
                        if let copy = event.copy() {
                            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                                owner.receive(type, event: copy)
                            }
                            CFRunLoopWakeUp(CFRunLoopGetMain())
                        }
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
        pending = nil
        cancelled?()
    }

    private func receive(_ event: NSEvent) {
        if let cg = event.cgEvent { receive(cg.type, event: cg) }
    }

    func receive(_ type: CGEventType, event: CGEvent) {
        let point = event.location
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            cancelled?()
            pending = nil
            guard let screen = NSScreen.screens.first(where: { CGDisplayBounds(displayID($0)).contains(point) }) else { return }
            let click = DisplayClick(display: displayID(screen), point: point, timestamp: Double(event.timestamp) / 1e9,
                                     pid: pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID)),
                                     button: Int(event.getIntegerValueField(.mouseEventButtonNumber)),
                                     count: Int(event.getIntegerValueField(.mouseEventClickState)), flags: event.flags)
            pending = (click, ClickGesture(at: point), began?(click) ?? false)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            pending?.gesture.track(point)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let p = pending, p.click.button == Int(event.getIntegerValueField(.mouseEventButtonNumber)) else { return }
            pending = nil
            guard p.menu || p.gesture.qualifies(at: point, modified: false) else { cancelled?(); return }
            memory.remember(p.click.display)
            completed?(p.click)
        default: break
        }
    }
}
