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

/// Failure to enumerate a sibling leaves uniqueness unknown. Read all instances
/// of the same bundle on the worker, including minimized and full-screen windows.
private func signatures(of pids: [pid_t], bundle: String) -> [AXUIElement: WindowSignature]? {
    var result: [AXUIElement: WindowSignature] = [:]
    for pid in pids {
        guard let windows = attribute(applicationElement(pid), kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        var ordinal = 0
        for window in windows {
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(window, [kAXSubroleAttribute, kAXTitleAttribute] as CFArray,
                                                         [], &values) == .success, let attrs = values as? [AnyObject],
                  attrs.count == 2, let role = attrs[0] as? String else { return nil }
            guard role == kAXStandardWindowSubrole else { continue }
            result[window] = WindowSignature(bundle: bundle, title: attrs[1] as? String, ordinal: ordinal)
            ordinal += 1
        }
    }
    return result
}

/// Puts windows back where they were on an extended desktop. Within a session windows
/// are recognized by their AX identity; across restarts by app and title digest
/// (`LayoutArchive`, saved to Application Support). A user's operation always wins:
/// window following decides first, and its moves claim the window here.
final class LayoutRestore {
    var sleeping = false { didSet { if sleeping { generation &+= 1; deciding.removeAll(); flush() } } }
    private var memory = LayoutMemory<WindowHandle>()
    private let store: LayoutArchiveFile
    private var recordedSignatures: [WindowHandle: WindowSignature] = [:]
    private var baselines: [WindowHandle: LayoutArchive] = [:]
    private var deciding: [WindowHandle: UUID] = [:]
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
            deciding.removeAll()
            baselines.removeAll()
            lastDisplays = []
            attempts = [:]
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
    func placeNewWindow(_ window: AXUIElement, fallback: @escaping () -> Void) -> Bool {
        guard timer != nil, !sleeping, let pid = processID(of: window) else { return false }
        let displays = synchronizeTopology()
        guard displays.count > 1 else { return false }
        let key = WindowHandle(pid: pid, element: window)
        if memory.isPending(key) || deciding[key] != nil { return true }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular, let bundle = app.bundleIdentifier else { return false }
        let baseline = baselines.removeValue(forKey: key) ?? store.archive.baseline(for: bundle, on: displays)
        guard baseline.hasLayout(for: displays) else { return false }
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .filter { $0.activationPolicy == .regular }.map(\.processIdentifier)
        let token = UUID()
        deciding[key] = token
        worker.async { [weak self] in
            let current = signatures(of: pids, bundle: bundle)
            let record = current.flatMap { baseline.matches(for: $0, on: displays, at: Date())[window] }
            DispatchQueue.main.async {
                guard let self, self.deciding[key] == token else { return }
                self.deciding.removeValue(forKey: key)
                guard !app.isTerminated, displays == self.synchronizeTopology(), !self.memory.isPending(key) else { return }
                guard let record, let screen = displays.first(where: { $0.id == record.screen.id }) else { fallback(); return }
                self.generation &+= 1
                self.recordedSignatures[key] = record.signature
                if app.isHidden || attribute(window, kAXMinimizedAttribute) as? Bool == true {
                    self.memory.deferPlacement(record.placement, for: key)
                } else if !place(window, at: screen.restoring(record.frame, from: record.placement.display)) {
                    fallback()
                }
            }
        }
        return true
    }

    func isPending(_ window: AXUIElement) -> Bool {
        guard memory.hasPendingMoves || !deciding.isEmpty, let pid = processID(of: window) else { return false }
        let key = WindowHandle(pid: pid, element: window)
        return memory.isPending(key) || deciding[key] != nil
    }

    /// A user's newer action takes precedence over a reconnect still waiting for this window.
    func claim(_ window: AXUIElement) {
        guard timer != nil, !sleeping, synchronizeTopology().count > 1, let pid = processID(of: window) else { return }
        generation &+= 1
        let key = WindowHandle(pid: pid, element: window)
        deciding.removeValue(forKey: key)
        baselines.removeValue(forKey: key)
        memory.finish(key)
        attempts.removeValue(forKey: key)
    }

    func terminated(pid: pid_t) {
        generation &+= 1
        memory.forget { $0.pid == pid }
        deciding = deciding.filter { $0.key.pid != pid }
        baselines = baselines.filter { $0.key.pid != pid }
        recordedSignatures = recordedSignatures.filter { $0.key.pid != pid }
        attempts = attempts.filter { $0.key.pid != pid }
    }

    private func synchronizeTopology() -> [Display] {
        let displays = DisplayTopology.screens.map(displayInfo)
        guard !displays.isEmpty, displays != lastDisplays else { return displays }
        if !lastDisplays.isEmpty {
            generation &+= 1
            settleUntil = ProcessInfo.processInfo.systemUptime + 1.5
        }
        deciding.removeAll()
        baselines.removeAll()
        recordedSignatures.removeAll()
        attempts.removeAll()
        lastDisplays = displays
        _ = memory.observe(displays: displays, windows: [:], settled: false)
        return displays
    }

    private func sample() {
        guard !sleeping, timer != nil else { return }
        let displays = synchronizeTopology()
        let now = ProcessInfo.processInfo.systemUptime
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
                    for key in destroyed {
                        self.recordedSignatures.removeValue(forKey: key)
                        self.baselines.removeValue(forKey: key)
                        self.deciding.removeValue(forKey: key)
                    }
                }
                let records = self.memory.awaitingArchive
                    ? self.store.archive.matches(for: result.signatures, on: displays, at: Date()) : [:]
                let moves = self.memory.observe(displays: displays, windows: result.placements,
                                                settled: true, unavailable: result.unavailable, archived: records.mapValues(\.placement))
                for (key, frame) in moves {
                    _ = place(key.element, at: frame)
                    if self.attempts[key, default: 0] >= 2 {
                        self.memory.finish(key)
                        self.attempts.removeValue(forKey: key)
                    } else { self.attempts[key, default: 0] += 1 }
                }
                // The sample contains pre-move frames. Only untouched, visible windows can be recorded.
                let visible = result.placements.filter {
                    !result.unavailable.contains($0.key) && !self.memory.isPending($0.key) && self.deciding[$0.key] == nil && moves[$0.key] == nil
                }
                var previous: [WindowSignature] = []
                var originals: [String: LayoutArchive] = [:]
                let windows = visible.compactMap { key, placement -> (WindowSignature, WindowPlacement)? in
                    guard let signature = result.signatures[key] else { return nil }
                    if self.recordedSignatures[key] == nil {
                        if originals[signature.bundle] == nil {
                            originals[signature.bundle] = self.store.archive.baseline(for: signature.bundle, on: displays)
                        }
                        self.baselines[key] = originals[signature.bundle]
                    }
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
