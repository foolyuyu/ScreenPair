import AppKit
import ScreenPairCore

/// Some launch and open requests present a dialog in a different process before the
/// requested application even starts. WindowServer identifies a new visible surface,
/// then Accessibility identifies the matching dialog and whether its position is writable.
final class PresentedDialogs {
    private struct Surface {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
    }
    private struct Arrival {
        let display: CGDirectDisplayID
        let since: TimeInterval
        var dialog: AXUIElement?
        var wroteAt: TimeInterval?
    }
    var alreadyHandled: (AXUIElement) -> Bool = { _ in false }
    var didPlace: ((pid_t, AXUIElement) -> Void)?
    private let destination: (NSRunningApplication) -> CGDirectDisplayID?
    private var visible: Set<CGWindowID> = []
    private var arrivals: [CGWindowID: Arrival] = [:]
    private var timer: Timer?
    private var fastUntil: TimeInterval = 0
    private var enabled = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(destination: @escaping (NSRunningApplication) -> CGDirectDisplayID?) {
        self.destination = destination
    }

    func start() {
        guard !enabled else { return }
        enabled = true
        reset()
        schedule()
    }

    func reset() {
        guard enabled else { return }
        visible = Set(surfaces().map(\.id))
        arrivals.removeAll()
        fastUntil = 0
    }

    func stop() {
        enabled = false
        timer?.invalidate()
        timer = nil
        visible.removeAll()
        arrivals.removeAll()
    }

    func wake() {
        guard enabled else { return }
        let idle = fastUntil <= now
        fastUntil = now + 2
        if idle { schedule() }
    }

    private func schedule() {
        timer?.invalidate()
        let delay = now < fastUntil || !arrivals.isEmpty ? 0.12 : 0.85
        let next = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.enabled else { return }
            self.scan()
            self.schedule()
        }
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    private func surfaces() -> [Surface] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let layer = row[kCGWindowLayer as String] as? Int, (0...Int(CGWindowLevelForKey(.modalPanelWindow))).contains(layer),
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: raw), frame.width >= 32, frame.height >= 32 else { return nil }
            return Surface(id: id, pid: pid, frame: frame)
        }
    }

    private func matchingDialog(_ surface: Surface, in list: [Surface]) -> AXUIElement? {
        let app = applicationElement(surface.pid)
        let preferred = [kAXFocusedWindowAttribute, kAXMainWindowAttribute].compactMap { elementAttribute(app, $0) }
        let windows = Set(preferred + (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []))
        let matches = windows.filter { window in
            guard processID(of: window) == surface.pid, attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
                  let frame = windowFrame(window), near(frame, surface.frame) else { return false }
            let role = attribute(window, kAXSubroleAttribute) as? String
            return [kAXDialogSubrole, kAXSystemDialogSubrole, "AXApplicationDialog", "AXApplicationAlertDialog"].contains(role) ||
                attribute(window, kAXModalAttribute) as? Bool == true
        }
        if matches.count < 2 { return matches.first }
        // Identical dialogs can occupy exactly the same rectangle. Hit-test the front
        // surface within this owner before choosing between distinct Accessibility windows.
        let point = CGPoint(x: surface.frame.midX, y: surface.frame.minY + 14)
        guard list.first(where: { $0.pid == surface.pid && $0.frame.contains(point) })?.id == surface.id else { return nil }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        if matches.contains(hit) { return hit }
        guard let window = elementAttribute(hit, kAXWindowAttribute), matches.contains(window) else { return nil }
        return window
    }

    private func scan() {
        let list = surfaces()
        let ids = Set(list.map(\.id))
        let new = ids.subtracting(visible)
        visible = ids
        let time = now
        arrivals = arrivals.filter { ids.contains($0.key) && time - $0.value.since < 1.6 }
        guard !new.isEmpty || !arrivals.isEmpty else { return }
        let screens = DisplayTopology.screens
        guard screens.count > 1 else { arrivals.removeAll(); return }
        let displays = Dictionary(uniqueKeysWithValues: screens.map { (displayID($0), displayInfo($0)) })
        let geometry = screens.compactMap { displays[displayID($0)] }
        for surface in list {
            let current = Display.containingMost(of: surface.frame, in: geometry)?.id
            if new.contains(surface.id), let owner = NSRunningApplication(processIdentifier: surface.pid),
               let id = destination(owner), let target = displays[id], target.id != current {
                arrivals[surface.id] = Arrival(display: id, since: time)
            }
            guard var arrival = arrivals[surface.id], let target = displays[arrival.display] else { continue }
            if current == target.id {
                if let window = arrival.dialog { didPlace?(surface.pid, window) }
                arrivals.removeValue(forKey: surface.id)
                continue
            }
            if let wroteAt = arrival.wroteAt, time - wroteAt < 0.25 { continue }
            guard let window = arrival.dialog ?? matchingDialog(surface, in: list) else { continue }
            var writable = DarwinBoolean(false)
            guard !alreadyHandled(window), AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &writable) == .success,
                  writable.boolValue else {
                arrivals.removeValue(forKey: surface.id)
                continue
            }
            // Move only the existing native panel. Retain its size, focus and buttons.
            let size = surface.frame.size
            let origin = CGPoint(x: max(target.usable.minX, (target.usable.midX - size.width / 2).rounded()),
                                 y: max(target.usable.minY, (target.usable.midY - size.height / 2).rounded()))
            _ = setPosition(window, to: origin)
            arrival.dialog = window
            arrival.wroteAt = time
            arrivals[surface.id] = arrival
        }
    }
}
