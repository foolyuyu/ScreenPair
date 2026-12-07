import AppKit
import ApplicationServices
import ScreenPairCore

final class WindowFollowing {
    private struct Intent {
        let bundle: String
        let pid: pid_t?
        let display: CGDirectDisplayID
        let origin: AXUIElement?
        var handoff: FinderHandoff? = nil
    }
    private static let modified: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private let mover: WindowMover
    private let excluded: (String) -> Bool
    var dock = true
    var withinApps = true
    var fromFinder = true
    private var monitor: Any?
    private var intent: Intent?
    private var gesture: ClickGesture?
    private var released = false
    private var generation = 0
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var validUntil: TimeInterval = 0

    init(mover: WindowMover, excluded: @escaping (String) -> Bool) {
        self.mover = mover
        self.excluded = excluded
    }

    func setMonitoring(_ enabled: Bool) {
        if enabled && monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                                                    .rightMouseDown, .otherMouseDown]) { [weak self] in self?.handle($0) }
        } else if !enabled {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            cancel()
            detach()
        }
    }

    func cancel() {
        generation &+= 1
        intent = nil
        gesture = nil
        released = false
    }

    private func detach() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        observedPID = nil
    }

    private func observeFocus(of pid: pid_t) {
        guard observedPID != pid else { return }
        detach()
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, ref in
            guard let ref else { return }
            Unmanaged<WindowFollowing>.fromOpaque(ref).takeUnretainedValue().checkFocus()
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        let app = applicationElement(pid)
        let ref = Unmanaged.passUnretained(self).toOpaque()
        for event in [kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification, kAXMainWindowChangedNotification] {
            AXObserverAddNotification(created, app, event as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
        observedPID = pid
    }

    private func handle(_ event: NSEvent) {
        guard let point = event.cgEvent?.location else { return }
        let modified = !event.modifierFlags.intersection(Self.modified).isEmpty
        switch event.type {
        case .leftMouseDown:
            cancel()
            guard !modified, NSScreen.screens.count > 1,
                  let screen = NSScreen.screens.first(where: { CGDisplayBounds(displayID($0)).contains(point) }),
                  let hit = hitElement(at: point) else { return }
            let display = displayID(screen)
            if dock, let bundle = dockBundle(hit), !excluded(bundle) {
                intent = Intent(bundle: bundle, pid: nil, display: display, origin: nil)
            } else if withinApps || fromFinder, let pid = processID(of: hit),
                      let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular, let bundle = app.bundleIdentifier, !excluded(bundle) {
                if fromFinder, event.clickCount == 2, bundle == "com.apple.finder",
                   let handoff = FinderHandoff.from(hit: hit), !excluded(handoff.bundle) {
                    intent = Intent(bundle: handoff.bundle, pid: nil, display: display, origin: nil, handoff: handoff)
                    gesture = ClickGesture(at: point)
                    return
                }
                guard withinApps else { return }
                let window: AXUIElement?
                if attribute(hit, kAXRoleAttribute) as? String == kAXWindowRole {
                    window = hit
                } else {
                    window = elementAttribute(hit, kAXWindowAttribute) ?? elementAttribute(hit, kAXTopLevelUIElementAttribute)
                        ?? elementAttribute(applicationElement(pid), kAXFocusedWindowAttribute)
                }
                guard let window, windowFrame(window)?.contains(point) == true else { return }
                intent = Intent(bundle: bundle, pid: pid, display: display, origin: window)
                observeFocus(of: pid)
            }
            if intent != nil { gesture = ClickGesture(at: point) }
        case .leftMouseDragged:
            gesture?.track(point)
        case .leftMouseUp:
            guard let intent, gesture?.qualifies(at: point, modified: modified) == true else { cancel(); return }
            released = true
            let coldLaunch = intent.origin == nil
            validUntil = ProcessInfo.processInfo.systemUptime + (coldLaunch ? 8.5 : 2.6)
            let epoch = generation
            // A cold launch has no Accessibility observer yet. Some apps also omit focus notifications.
            let delays = coldLaunch ? [0.12, 0.35, 0.8, 1.5, 2.6, 4.4, 6.5, 8] : [0.09, 0.4, 1.1, 2.4]
            for delay in delays {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, epoch == self.generation else { return }
                    self.checkFocus()
                }
            }
        default:
            cancel()
        }
    }

    private func checkFocus() {
        guard released, let intent, ProcessInfo.processInfo.systemUptime <= validUntil,
              let active = NSWorkspace.shared.frontmostApplication, active.bundleIdentifier == intent.bundle,
              intent.pid == nil || active.processIdentifier == intent.pid,
              let destination = NSScreen.screens.first(where: { displayID($0) == intent.display }),
              let focused = elementAttribute(applicationElement(active.processIdentifier), kAXFocusedWindowAttribute) else { return }
        if let origin = intent.origin, CFEqual(focused, origin) { return }
        guard intent.handoff?.accepts(focused) != false, movable(focused), windowFrame(focused) != nil else { return }
        cancel()
        mover.move(focused, to: destination)
    }
}
