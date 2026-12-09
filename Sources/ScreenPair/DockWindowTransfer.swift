import AppKit
import ScreenPairCore

/// Keep the selected window and destination fixed across the Dock's reopen operation.
final class DockWindowTransfer {
    private enum Phase { case exiting, positioning, entering }
    private final class Request {
        let window: AXUIElement
        let windowID: CGWindowID?
        var mayReveal = true
        var revealAttempts = 0
        var nextReveal: TimeInterval = 0
        var display: CGDirectDisplayID
        let start: TimeInterval
        var deadline: TimeInterval
        var mayRestoreMinimized: Bool
        let wasFull: Bool
        var fullFrame: CGRect
        var explicitFrame: CGRect?
        let completion: (WindowPlacement?) -> Void
        var phase: Phase
        var original: WindowPlacement?
        var recorded = false
        var triedMiniaturizedPosition = false
        var arrived: TimeInterval?
        var nextWrite: TimeInterval = 0
        var cancelled: TimeInterval?
        var reentries = 0
        var exitingSince: TimeInterval

        init(_ window: AXUIElement, _ display: CGDirectDisplayID, full: Bool, frame: CGRect,
             explicitFrame: CGRect?, completion: @escaping (WindowPlacement?) -> Void) {
            self.window = window
            self.windowID = processID(of: window).flatMap { serverWindowID(for: frame, pid: $0) }
            self.display = display
            self.fullFrame = frame
            self.explicitFrame = explicitFrame
            self.completion = completion
            start = ProcessInfo.processInfo.systemUptime
            deadline = start + 6
            mayRestoreMinimized = attribute(window, kAXMinimizedAttribute) as? Bool == true
            exitingSince = start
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
        if let active = pending[window] {
            guard active.cancelled == nil else { return false }
            active.mayReveal = true
            active.revealAttempts = 0
            if active.display != id || (explicit != nil && explicit != active.explicitFrame) {
                active.deadline = ProcessInfo.processInfo.systemUptime + 6
                active.display = id
                active.explicitFrame = explicit
                active.arrived = nil
                active.reentries = 0
            }
            return true
        }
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

    func yieldFocus() {
        // The placement may still finish, but a later gesture owns keyboard focus.
        for request in pending.values { request.mayReveal = false }
    }

    func interrupt(_ window: AXUIElement? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        for request in Array(pending.values) where window == nil || window == request.window {
            if request.wasFull { request.cancelled = request.cancelled ?? now }
            else { finish(request) }
        }
    }

    private func recordArrival(_ request: Request) {
        guard !request.recorded, let original = request.original, let target = screenWithID(request.display),
              original.display.id != displayInfo(target).id else { return }
        request.recorded = true
        request.completion(original)
    }

    private func finish(_ request: Request) {
        pending.removeValue(forKey: request.window)
        // Only retain undo for a window that actually arrived on the destination.
        if !request.recorded, request.original != nil, let frame = windowFrame(request.window),
           let screen = screenWithID(request.display), let pid = processID(of: request.window),
           (!request.wasFull || attribute(request.window, "AXFullScreen") as? Bool == true),
           windowIsOnScreen(request.window, pid: pid, id: request.windowID),
           Display.containingMost(of: frame, in: DisplayTopology.screens.map(displayInfo))?.id == displayInfo(screen).id {
            recordArrival(request)
        }
    }

    private func tick(_ r: Request) {
        guard pending[r.window] === r else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let screen = screenWithID(r.display)
        if screen == nil || now > r.deadline { r.cancelled = r.cancelled ?? now }
        if let cancelled = r.cancelled {
            guard r.wasFull, now - cancelled < 2.4 else { finish(r); return }
            // Restore the native mode if a drag, pause or disconnection interrupted the transfer.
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
            guard full == false, !near(frame, r.fullFrame) || now - r.exitingSince >= 0.9 else { return }
            r.phase = .positioning
        }
        if r.phase == .entering {
            if full == true {
                guard now >= r.nextWrite else { return }
                if source?.id == target.id {
                    if let pid = processID(of: r.window), windowIsOnScreen(r.window, pid: pid, id: r.windowID) { finish(r) }
                } else if r.reentries < 1, let source,
                          frame.width >= source.usable.width - 2, frame.height >= source.usable.height - 2,
                          set("AXFullScreen", false, on: r.window) {
                    // Some window managers apply a stale Space after acknowledging the new position.
                    r.reentries += 1
                    r.fullFrame = frame
                    r.exitingSince = now
                    r.arrived = nil
                    r.phase = .exiting
                }
                return
            }
            // The first write may arrive during AppKit's Space animation.
            guard now >= r.nextWrite else { return }
            r.phase = .positioning
        }
        if full == true { finish(r); return }
        if attribute(r.window, kAXMinimizedAttribute) as? Bool == true {
            guard r.mayRestoreMinimized else { finish(r); return }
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
        r.mayRestoreMinimized = false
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
            guard let pid = processID(of: r.window) else { return }
            if !windowIsOnScreen(r.window, pid: pid, id: r.windowID) {
                if now - arrived >= 0.28 { revealIfSelected(r, pid: pid, now: now) }
                return
            }
            recordArrival(r)
            // Some apps acknowledge AXPosition, then restore their saved frame after activation.
            if now - arrived >= 1.0 { finish(r) }
        }
    }

    private func revealIfSelected(_ r: Request, pid: pid_t, now: TimeInterval) {
        // On a display showing another application's fullscreen Space, AXPosition can
        // succeed on an inactive desktop. Ask macOS to show the already selected window.
        guard r.mayReveal, r.revealAttempts < 2, now >= r.nextReveal else { return }
        r.nextReveal = now + 0.65
        guard let owner = NSRunningApplication(processIdentifier: pid), !owner.isHidden,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == pid || front.bundleIdentifier.flatMap(DockApplication.init(bundle:))?.owns(owner) == true else { return }
        let app = applicationElement(pid)
        let selected = elementAttribute(app, kAXFocusedWindowAttribute) ?? elementAttribute(app, kAXMainWindowAttribute)
        guard selected == nil || selected == r.window else { return }
        r.revealAttempts += 1
        _ = set(kAXMainAttribute, true, on: r.window)
        _ = set(kAXFocusedAttribute, true, on: r.window)
        AXUIElementPerformAction(r.window, kAXRaiseAction as CFString)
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
