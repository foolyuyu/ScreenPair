import AppKit
import ScreenPairCore

/// AX identity survives a move and distinguishes two windows with identical frames.
private struct WindowHandle: Hashable {
    let pid: pid_t
    let element: AXUIElement
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.pid == rhs.pid && CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(pid); hasher.combine(CFHash(element)) }
}

private struct Sample {
    var placements: [WindowHandle: WindowPlacement] = [:]
    var signatures: [WindowHandle: WindowSignature] = [:]
    var unavailable: Set<WindowHandle> = []
}

// Batch attributes per window on a serial background queue. Busy apps cannot block the menu bar.
private func collect(_ apps: [(pid: pid_t, bundle: String, hidden: Bool)], displays: [Display]) -> Sample {
    let names = [kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute, "AXFullScreen", kAXTitleAttribute] as CFArray
    var sample = Sample()
    for app in apps {
        guard let windows = attribute(applicationElement(app.pid), kAXWindowsAttribute) as? [AXUIElement] else { continue }
        var ordinal = 0
        for window in windows {
            AXUIElementSetMessagingTimeout(window, 0.15)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(window, names, [], &values) == .success,
                  let attrs = values as? [AnyObject], attrs.count == 6,
                  attrs[0] as? String == kAXStandardWindowSubrole else { continue }
            let key = WindowHandle(pid: app.pid, element: window)
            sample.signatures[key] = WindowSignature(bundle: app.bundle, title: attrs[5] as? String, ordinal: ordinal)
            ordinal += 1
            guard attrs[4] as? Bool != true,
                  CFGetTypeID(attrs[1]) == AXValueGetTypeID(), CFGetTypeID(attrs[2]) == AXValueGetTypeID() else { continue }
            var point = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(attrs[1] as! AXValue, .cgPoint, &point), AXValueGetValue(attrs[2] as! AXValue, .cgSize, &size) else { continue }
            let frame = CGRect(origin: point, size: size)
            guard let screen = Display.containingMost(of: frame, in: displays) else { continue }
            sample.placements[key] = WindowPlacement(frame: frame, display: screen)
            if app.hidden || attrs[3] as? Bool == true { sample.unavailable.insert(key) }
        }
    }
    return sample
}

/// Standard windows of one app with their signatures, read on demand for a new window.
private func signatures(of pid: pid_t, bundle: String) -> [AXUIElement: WindowSignature] {
    let windows = attribute(applicationElement(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
    var result: [AXUIElement: WindowSignature] = [:]
    for window in windows where attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole {
        result[window] = WindowSignature(bundle: bundle, title: attribute(window, kAXTitleAttribute) as? String, ordinal: result.count)
    }
    return result
}

/// Puts windows back where they were on an extended desktop. Within a session windows
/// are recognized by their AX identity; across restarts by app and title digest
/// (`LayoutArchive`, saved to Application Support). A user's operation always wins:
/// window following decides first, and its moves claim the window here.
final class LayoutRestore {
    var sleeping = false { didSet { if sleeping { generation &+= 1; flush() } } }
    private var memory = LayoutMemory<WindowHandle>()
    private let store: LayoutArchiveFile
    private var recordedSignatures: [WindowHandle: WindowSignature] = [:]
    private var recordAfter: TimeInterval = 0
    private var returned = false
    private var fromArchive: Set<WindowHandle> = []
    private var lastDisplays: [Display] = []
    private var settleUntil: TimeInterval = 0
    private var timer: Timer?
    private var generation = 0
    private var inFlight = false
    private var lastPrune: TimeInterval = 0
    private var attempts: [WindowHandle: Int] = [:]
    private let worker = DispatchQueue(label: "ScreenPair.layout-sampler", qos: .utility)

    init(archiveURL: URL? = URL.applicationSupportDirectory.appendingPathComponent("ScreenPair/layouts.json")) {
        store = LayoutArchiveFile(url: archiveURL)
    }

    func flush() { store.flush() }

    func enable(_ on: Bool) {
        if on && timer == nil {
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.sample() }
            timer.tolerance = 0.4
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            sample()
        } else if !on && timer != nil {
            generation &+= 1
            timer?.invalidate()
            timer = nil
            // Pausing stops recording and placing. The saved archive stays.
            memory = LayoutMemory()
            recordedSignatures.removeAll()
            lastDisplays = []
            attempts = [:]
            fromArchive = []
            returned = false
            flush()
        }
    }

    func topologyChanged() {
        guard timer != nil else { return }
        generation &+= 1
        settleUntil = ProcessInfo.processInfo.systemUptime + 1.5
        attempts = [:]
        sample()
    }

    /// A new window that no user operation accounts for. Returns true when this window is
    /// being restored here, so that window following leaves it alone.
    func placeNewWindow(_ window: AXUIElement) -> Bool {
        guard timer != nil, !sleeping, let pid = processID(of: window) else { return false }
        if isPending(window) { return true }
        let key = WindowHandle(pid: pid, element: window)
        guard !fromArchive.contains(key), let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular, let bundle = app.bundleIdentifier,
              let launched = app.launchDate, Date().timeIntervalSince(launched) < 20 else { return false }
        // Only windows an app restores while it starts. Later windows follow the pointer.
        let displays = DisplayTopology.screens.map(displayInfo)
        guard displays.count > 1, store.archive.hasLayout(for: displays) else { return false }
        let current = signatures(of: pid, bundle: bundle)
        guard let frame = store.archive.places(for: current, on: displays)[window] else { return false }
        fromArchive.insert(key)
        return place(window, at: frame)
    }

    func isPending(_ window: AXUIElement) -> Bool {
        guard memory.hasPendingMoves, let pid = processID(of: window) else { return false }
        return memory.isPending(WindowHandle(pid: pid, element: window))
    }

    /// A user's newer action takes precedence over a reconnect still waiting for this window.
    func claim(_ window: AXUIElement) {
        guard let pid = processID(of: window) else { return }
        let key = WindowHandle(pid: pid, element: window)
        memory.finish(key)
        attempts.removeValue(forKey: key)
    }

    func terminated(pid: pid_t) {
        generation &+= 1
        memory.forget { $0.pid == pid }
        recordedSignatures = recordedSignatures.filter { $0.key.pid != pid }
        attempts = attempts.filter { $0.key.pid != pid }
        fromArchive = fromArchive.filter { $0.pid != pid }
    }

    private func sample() {
        guard !sleeping, timer != nil else { return }
        let displays = DisplayTopology.screens.map(displayInfo)
        guard !displays.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if displays != lastDisplays {
            if !lastDisplays.isEmpty { generation &+= 1; settleUntil = now + 1.5 }
            // Windows that were not tracked before the display came back (their app or
            // ScreenPair restarted meanwhile) may still be known to the archive.
            if !lastDisplays.isEmpty, displays.count > 1, !Set(displays.map(\.id)).subtracting(lastDisplays.map(\.id)).isEmpty,
               store.archive.hasLayout(for: displays) { returned = true }
            // Do not record the arrangement macOS leaves right after a change.
            recordedSignatures.removeAll()
            recordAfter = now + 8
            lastDisplays = displays
            _ = memory.observe(displays: displays, windows: [:], settled: false)
        }
        // Keep the frozen extended layout across single-display operation; only an
        // extended desktop can sample AX windows or apply a saved placement.
        guard displays.count > 1, !inFlight, now >= settleUntil else { return }
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, String, Bool)? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, app.processIdentifier != getpid() else { return nil }
            return (app.processIdentifier, id, app.isHidden)
        }
        let prune = now - lastPrune > 60
        let previous = prune ? memory.trackedWindows : []
        if prune { lastPrune = now }
        let epoch = generation
        inFlight = true
        worker.async { [weak self] in
            let result = collect(apps, displays: displays)
            let destroyed = previous.filter { key in
                guard result.placements[key] == nil else { return false }
                var role: CFTypeRef?
                return AXUIElementCopyAttributeValue(key.element, kAXRoleAttribute as CFString, &role) == .invalidUIElement
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                guard epoch == self.generation, displays == DisplayTopology.screens.map(displayInfo) else { return }
                if !destroyed.isEmpty {
                    self.memory.forget { destroyed.contains($0) }
                    for key in destroyed { self.recordedSignatures.removeValue(forKey: key) }
                }
                let moves = self.memory.observe(displays: displays, windows: result.placements,
                                                settled: true, unavailable: result.unavailable)
                for (key, frame) in moves {
                    _ = place(key.element, at: frame)
                    if self.attempts[key, default: 0] >= 2 {
                        self.memory.finish(key)
                        self.attempts.removeValue(forKey: key)
                    } else { self.attempts[key, default: 0] += 1 }
                }
                if self.returned {
                    self.returned = false
                    let untracked = result.signatures.filter { self.memory.isPending($0.key) == false && moves[$0.key] == nil }
                    for (key, frame) in self.store.archive.places(for: untracked, on: displays) where !result.unavailable.contains(key) {
                        self.fromArchive.insert(key)
                        _ = place(key.element, at: frame)
                    }
                }
                // Record only a settled desktop, and never a window still waiting to be restored.
                guard moves.isEmpty, ProcessInfo.processInfo.systemUptime >= self.recordAfter else { return }
                let visible = result.placements.filter { !result.unavailable.contains($0.key) && !self.memory.isPending($0.key) }
                var previous: [WindowSignature] = []
                let windows = visible.compactMap { key, placement -> (WindowSignature, WindowPlacement)? in
                    guard let signature = result.signatures[key] else { return nil }
                    if let old = self.recordedSignatures.updateValue(signature, forKey: key), old.title != signature.title {
                        previous.append(old)
                    }
                    return (signature, placement)
                }
                self.store.record(windows, on: displays, replacing: previous)
            }
        }
    }
}
