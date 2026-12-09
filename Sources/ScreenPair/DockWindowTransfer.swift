import AppKit
import ScreenPairCore

/// Keep the selected window and destination fixed across the Dock's reopen operation.
final class DockWindowTransfer {
    private enum Phase { case exiting, positioning, entering }
    private final class Request {
        let window: AXUIElement
        let display: CGDirectDisplayID
        let start: TimeInterval
        let wasFull: Bool
        let fullFrame: CGRect
        let explicitFrame: CGRect?
        let completion: (WindowPlacement?) -> Void
        var phase: Phase
        var original: WindowPlacement?
        var recorded = false
        var triedMiniaturizedPosition = false
        var arrived: TimeInterval?
        var nextWrite: TimeInterval = 0
        var cancelled: TimeInterval?

        init(_ window: AXUIElement, _ display: CGDirectDisplayID, full: Bool, frame: CGRect,
             explicitFrame: CGRect?, completion: @escaping (WindowPlacement?) -> Void) {
            self.window = window
            self.display = display
            self.fullFrame = frame
            self.explicitFrame = explicitFrame
            self.completion = completion
            start = ProcessInfo.processInfo.systemUptime
            wasFull = full
            phase = full ? .exiting : .positioning
        }
    }

    private var pending: [AXUIElement: Request] = [:]

    private func set(_ key: String, _ value: Bool, on window: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(window, key as CFString, &writable) == .success, writable.boolValue else { return false }
        return AXUIElementSetAttributeValue(window, key as CFString, value ? kCFBooleanTrue : kCFBooleanFalse) == .success
    }

    func start(_ window: AXUIElement, on screen: NSScreen, frame explicit: CGRect? = nil,
               completion: @escaping (WindowPlacement?) -> Void) -> Bool {
        let id = displayID(screen)
        if let active = pending[window] { return active.display == id && active.cancelled == nil }
        guard let frame = windowFrame(window) else { return false }
        let full = attribute(window, "AXFullScreen") as? Bool == true
        if full {
            guard let source = Display.containingMost(of: frame, in: DisplayTopology.screens.map(displayInfo)) else { return false }
            if source.id == displayInfo(screen).id { completion(nil); return true }
            // Exiting one side of Split View would also disrupt the other application's Space.
            guard NSScreen.screensHaveSeparateSpaces,
                  frame.width >= source.usable.width - 2, frame.height >= source.usable.height - 2,
                  set("AXFullScreen", false, on: window) else { return false }
        } else if !movable(window, panels: true, allowMinimized: true) { return false }
        let request = Request(window, id, full: full, frame: frame, explicitFrame: explicit, completion: completion)
        pending[window] = request
        tick(request)
        return true
    }

    func interrupt() {
        let now = ProcessInfo.processInfo.systemUptime
        for request in Array(pending.values) {
            if request.wasFull { request.cancelled = request.cancelled ?? now }
            else { finish(request) }
        }
    }

    private func recordArrival(_ request: Request) {
        guard !request.recorded, let original = request.original else { return }
        request.recorded = true
        request.completion(original)
    }

    private func finish(_ request: Request) {
        pending.removeValue(forKey: request.window)
        // A second click can interrupt the settling interval immediately after a successful write.
        if !request.recorded, request.original != nil, let frame = windowFrame(request.window),
           let screen = screenWithID(request.display),
           Display.containingMost(of: frame, in: DisplayTopology.screens.map(displayInfo))?.id == displayInfo(screen).id {
            recordArrival(request)
        }
    }

    private func tick(_ r: Request) {
        guard pending[r.window] === r else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let screen = screenWithID(r.display)
        if screen == nil || now - r.start > 6 { r.cancelled = r.cancelled ?? now }
        if let cancelled = r.cancelled {
            guard r.wasFull, now - cancelled < 2.4 else { finish(r); return }
            // If we asked AppKit to leave full screen, return ownership in the original
            // mode even when a new click or a disconnected monitor cancelled the move.
            if DisplayTopology.sessionActive, let full = attribute(r.window, "AXFullScreen") as? Bool {
                if full && (r.phase != .exiting || now - r.start >= 1) { finish(r); return }
                if !full && now >= r.nextWrite {
                    _ = set("AXFullScreen", true, on: r.window)
                    r.nextWrite = now + 0.45
                }
            }
        } else if let screen, let frame = windowFrame(r.window) {
            advance(r, frame: frame, screen: screen, now: now)
        }
        if pending[r.window] === r {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.tick(r) }
        }
    }

    private func advance(_ r: Request, frame: CGRect, screen: NSScreen, now: TimeInterval) {
        let full = attribute(r.window, "AXFullScreen") as? Bool
        let target = displayInfo(screen)
        let source = Display.containingMost(of: frame, in: DisplayTopology.screens.map(displayInfo))
        if r.phase == .exiting {
            guard full == false, !near(frame, r.fullFrame) || now - r.start >= 0.9 else { return }
            r.phase = .positioning
        }
        if r.phase == .entering {
            if full == true {
                if source?.id == target.id, now - (r.arrived ?? now) > 0.9 { finish(r) }
                return
            }
            // The first write may arrive during AppKit's Space animation.
            guard now >= r.nextWrite else { return }
            r.phase = .positioning
        }
        if full == true { finish(r); return }
        if attribute(r.window, kAXMinimizedAttribute) as? Bool == true {
            // Set the restore frame before the Dock shows it when the app allows the write.
            if !r.triedMiniaturizedPosition, source?.id != target.id {
                r.triedMiniaturizedPosition = true
                position(r, frame: frame, source: source, target: target, minimized: true)
            }
            // Some launchers only activate their helper and leave the real window minimized.
            if now - r.start > 0.25, now >= r.nextWrite {
                _ = set(kAXMinimizedAttribute, false, on: r.window)
                r.nextWrite = now + 0.35
            }
            return
        }
        if source?.id != target.id || r.explicitFrame.map({ !near(frame, $0) }) == true {
            r.arrived = nil
            guard now >= r.nextWrite else { return }
            position(r, frame: frame, source: source, target: target)
            r.nextWrite = now + 0.14
            return
        }
        let arrived = r.arrived ?? now
        r.arrived = arrived
        if r.wasFull {
            guard now - arrived >= 0.20, now >= r.nextWrite else { return }
            if set("AXFullScreen", true, on: r.window) { r.phase = .entering }
            r.nextWrite = now + 0.6
        } else {
            recordArrival(r)
            // Some apps acknowledge AXPosition, then restore their saved frame after activation.
            if now - arrived >= 1.0 { finish(r) }
        }
    }

    private func position(_ request: Request, frame: CGRect, source: Display?, target: Display, minimized: Bool = false) {
        var destination = target.centeredFrame(for: frame.size)
        if let source {
            if request.original == nil, source.id != target.id {
                request.original = WindowPlacement(frame: frame, display: source)
            }
            destination = near(frame, source.usable) ? target.usable : target.fit(frame, from: source)
        }
        _ = place(request.window, at: request.explicitFrame ?? destination, panels: true, allowMinimized: minimized)
    }
}
