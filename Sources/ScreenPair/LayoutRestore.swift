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
    var unavailable: Set<WindowHandle> = []
}

// Batch attributes per window on a serial background queue. Busy apps cannot block the menu bar.
private func collect(_ apps: [(pid: pid_t, hidden: Bool)], displays: [Display]) -> Sample {
    let names = [kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute, "AXFullScreen"] as CFArray
    var sample = Sample()
    for app in apps {
        guard let windows = attribute(applicationElement(app.pid), kAXWindowsAttribute) as? [AXUIElement] else { continue }
        for window in windows {
            AXUIElementSetMessagingTimeout(window, 0.15)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(window, names, [], &values) == .success,
                  let attrs = values as? [AnyObject], attrs.count == 5,
                  attrs[0] as? String == kAXStandardWindowSubrole, attrs[4] as? Bool != true,
                  CFGetTypeID(attrs[1]) == AXValueGetTypeID(), CFGetTypeID(attrs[2]) == AXValueGetTypeID() else { continue }
            var point = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(attrs[1] as! AXValue, .cgPoint, &point), AXValueGetValue(attrs[2] as! AXValue, .cgSize, &size) else { continue }
            let frame = CGRect(origin: point, size: size)
            guard let screen = Display.containingMost(of: frame, in: displays) else { continue }
            let key = WindowHandle(pid: app.pid, element: window)
            sample.placements[key] = WindowPlacement(frame: frame, display: screen)
            if app.hidden || attrs[3] as? Bool == true { sample.unavailable.insert(key) }
        }
    }
    return sample
}

final class LayoutRestore {
    var sleeping = false { didSet { if sleeping { generation &+= 1 } } }
    private var memory = LayoutMemory<WindowHandle>()
    private var lastDisplays: [Display] = []
    private var settleUntil: TimeInterval = 0
    private var timer: Timer?
    private var generation = 0
    private var inFlight = false
    private var lastPrune: TimeInterval = 0
    private var attempts: [WindowHandle: Int] = [:]
    private let worker = DispatchQueue(label: "ScreenPair.layout-sampler", qos: .utility)
    private let excluded: (String) -> Bool
    init(excluded: @escaping (String) -> Bool) { self.excluded = excluded }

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
            memory = LayoutMemory()
            lastDisplays = []
            attempts = [:]
        }
    }

    func topologyChanged() {
        guard timer != nil else { return }
        generation &+= 1
        settleUntil = ProcessInfo.processInfo.systemUptime + 1.5
        attempts = [:]
        sample()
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
        attempts = attempts.filter { $0.key.pid != pid }
    }

    private func sample() {
        guard !sleeping, timer != nil else { return }
        let displays = DisplayTopology.screens.map(displayInfo)
        guard !displays.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if displays != lastDisplays {
            if !lastDisplays.isEmpty { generation &+= 1; settleUntil = now + 1.5 }
            lastDisplays = displays
            _ = memory.observe(displays: displays, windows: [:], settled: false)
        }
        // Keep the frozen extended layout across single-display operation; only an
        // extended desktop can sample AX windows or apply a saved placement.
        guard displays.count > 1, !inFlight, now >= settleUntil else { return }
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, Bool)? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, !excluded(id) else { return nil }
            return (app.processIdentifier, app.isHidden)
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
                if !destroyed.isEmpty { self.memory.forget { destroyed.contains($0) } }
                let moves = self.memory.observe(displays: displays, windows: result.placements,
                                                settled: true, unavailable: result.unavailable)
                for (key, frame) in moves {
                    _ = place(key.element, at: frame)
                    if self.attempts[key, default: 0] >= 2 {
                        self.memory.finish(key)
                        self.attempts.removeValue(forKey: key)
                    } else { self.attempts[key, default: 0] += 1 }
                }
            }
        }
    }
}
