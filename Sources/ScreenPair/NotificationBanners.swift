import AppKit
import ApplicationServices

/// A nil snapshot is the open history panel or an unobserved session. Seed from the
/// next snapshot so enabling the rule never takes ownership of existing notifications.
struct NotificationStack<Card: Hashable> {
    private var previous: Set<Card>?
    private(set) var destination: CGDirectDisplayID?

    @discardableResult mutating func update(_ cards: Set<Card>?, chooseDisplay: () -> CGDirectDisplayID? = { nil }) -> Bool {
        defer { previous = cards }
        guard let cards, !cards.isEmpty else { destination = nil; return false }
        guard let previous, !cards.isSubset(of: previous) else { return false }
        destination = chooseDisplay()
        return true
    }
}

enum BannerCard: Hashable {
    case identifier(String)
    case element(AXUIElement)

    init(_ element: AXUIElement) {
        if let id = attribute(element, kAXIdentifierAttribute) as? String, !id.isEmpty {
            self = .identifier(id)
        } else {
            self = .element(element)
        }
    }
}

/// NotificationCenter draws its banners and alerts in a single transparent window.
/// The AX window technique follows BannerHither v0.2.0 (see LICENSE).
struct NotificationBannerAX {
    static let bundleID = "com.apple.notificationcenterui"
    private var lastHost: AXUIElement?
    enum Surface {
        case unknown, absent, history
        case stack(AXUIElement, [AXUIElement])
    }

    static func historyIsOpen(_ app: AXUIElement) -> Bool? {
        var focus: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focus) {
        case .success: return focus != nil
        case .noValue: return false
        default: return nil
        }
    }

    mutating func surface(in app: AXUIElement) -> Surface {
        guard let open = Self.historyIsOpen(app) else { return .unknown }
        if open { lastHost = nil; return .history }
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return .unknown }
        var emptyHost: AXUIElement?
        var incomplete = false
        for window in windows where attribute(window, kAXSubroleAttribute) as? String == kAXSystemDialogSubrole {
            guard let cards = Self.cards(in: window, kind: Self.kind, children: Self.children) else {
                incomplete = true
                continue
            }
            if !cards.isEmpty {
                lastHost = window
                return .stack(window, cards)
            }
            if window == lastHost { emptyHost = window }
        }
        if incomplete { return .unknown }
        // Keep the known host through dismissal so its native position can be restored.
        if let emptyHost { return .stack(emptyHost, []) }
        lastHost = nil
        return .absent
    }

    enum NodeKind { case card, container, other }

    private static func kind(of element: AXUIElement) -> NodeKind? {
        var values: CFArray?
        let names = [kAXRoleAttribute, kAXSubroleAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
              let attrs = values as? [AnyObject], attrs.count == 2, let role = attrs[0] as? String else { return nil }
        switch attrs[1] as? String {
        case "AXNotificationCenterBanner", "AXNotificationCenterAlert": return .card
        default: break
        }
        switch role {
        case kAXGroupRole, kAXScrollAreaRole, kAXListRole, kAXSplitGroupRole: return .container
        default: return .other
        }
    }

    private static func children(of element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) {
        case .success: return value as? [AXUIElement]
        case .noValue, .attributeUnsupported: return []
        default: return nil
        }
    }

    // The same banner roles occur under both a named list and anonymous scroll areas.
    // Read only the structure. Never descend into a card or accept a partial snapshot.
    static func cards<Node>(in root: Node, kind: (Node) -> NodeKind?, children: (Node) -> [Node]?) -> [Node]? {
        guard var remaining = children(root) else { return nil }
        var cards: [Node] = []
        for _ in 0..<64 {
            guard let node = remaining.popLast() else { return cards }
            switch kind(node) {
            case .card: cards.append(node)
            case .container:
                guard let nested = children(node) else { return nil }
                remaining.append(contentsOf: nested)
            case .other: break
            case nil: return nil
            }
        }
        return remaining.isEmpty ? cards : nil
    }

    static func topRightOrigin(host: CGSize, display: CGRect) -> CGPoint {
        CGPoint(x: display.maxX - host.width, y: display.minY)
    }
}

final class NotificationBanners {
    private struct Move {
        let application: AXUIElement
        let window: AXUIElement
        let nativeFrame: CGRect
        let nativeDisplay: CGDirectDisplayID
        let nativeBounds: CGRect
        var applied: CGPoint
    }

    private let target: () -> CGDirectDisplayID?
    private var topology = DisplayTopology([])
    private var observer: AXObserver?
    private var pid: pid_t?
    private var application: AXUIElement?
    private var probe = NotificationBannerAX()
    private var stack = NotificationStack<BannerCard>()
    private var move: Move?
    private var attemptsLeft = 0
    private var settleUntil: TimeInterval = 0
    private var retry: Timer?
    private var queued = false

    init(target: @escaping () -> CGDirectDisplayID?) { self.target = target }
    deinit { stop() }
    var isMonitoring: Bool { application != nil }

    func update(enabled: Bool, topology new: DisplayTopology) {
        guard enabled, new.isExtended, DisplayTopology.sessionActive,
              let running = NSRunningApplication.runningApplications(withBundleIdentifier: NotificationBannerAX.bundleID).first
        else { stop(); return }
        if topology != new || pid != running.processIdentifier {
            stop()
            topology = new
            pid = running.processIdentifier
            application = applicationElement(running.processIdentifier)
        }
        if observer == nil { observe(running.processIdentifier) }
        // The existing three-second app refresh also recovers dropped AX events and process restarts.
        evaluate()
    }

    private func observe(_ pid: pid_t) {
        guard let application else { return }
        let callback: AXObserverCallback = { observer, _, note, context in
            guard let context else { return }
            let owner = Unmanaged<NotificationBanners>.fromOpaque(context).takeUnretainedValue()
            guard owner.observer === observer else { return }
            owner.changed(note as String)
        }
        var candidate: AXObserver?
        guard AXObserverCreate(pid, callback, &candidate) == .success, let candidate else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        var subscribed = false
        for name in [kAXWindowCreatedNotification, kAXLayoutChangedNotification, kAXFocusedWindowChangedNotification,
                     kAXUIElementDestroyedNotification] {
            if AXObserverAddNotification(candidate, application, name as CFString, context) == .success { subscribed = true }
        }
        guard subscribed else { return }
        observer = candidate
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(candidate), .commonModes)
    }

    private func changed(_ name: String) {
        // The event can precede SwiftUI publishing the new card, including a second
        // delivery in a window that already contains a persistent alert.
        if name == kAXWindowCreatedNotification || name == kAXLayoutChangedNotification || name == kAXFocusedWindowChangedNotification {
            scheduleRetry()
        }
        guard !queued, let observer else { return }
        queued = true
        RunLoop.main.perform(inModes: [.common]) { [weak self, weak observer] in
            guard let self, let observer, self.observer === observer else { return }
            self.queued = false
            self.evaluate()
        }
    }

    private func scheduleRetry() {
        guard retry == nil else { return }
        let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.retry = nil
            self.evaluate()
        }
        RunLoop.main.add(timer, forMode: .common)
        retry = timer
    }

    private func evaluate() {
        guard let application else { return }
        guard DisplayTopology.sessionActive, AXIsProcessTrusted() else { stop(); return }
        switch probe.surface(in: application) {
        case .unknown: return
        case .history:
            stack.update(nil)
            move = nil
        case .absent:
            stack.update([])
            move = nil
        case let .stack(host, cards):
            if move?.window != host { move = nil }
            let now = ProcessInfo.processInfo.systemUptime
            if stack.update(Set(cards.map(BannerCard.init)), chooseDisplay: { target() }) {
                attemptsLeft = 3
                settleUntil = now + 0.8
            }
            if cards.isEmpty {
                restore()
                return
            }
            guard let destination = stack.destination, attemptsLeft > 0, now <= settleUntil, topology == DisplayTopology.read(),
                  topology.displays.contains(where: { $0.id == destination }),
                  let frame = windowFrame(host) else { return }
            let origin = NotificationBannerAX.topRightOrigin(host: frame.size, display: CGDisplayBounds(destination))
            guard !close(frame.origin, origin) else { return }
            attemptsLeft -= 1
            // Remember the system's origin before the first successful write to this host.
            let corner = CGPoint(x: frame.maxX - 1, y: frame.minY + 1)
            let native = topology.displays.first { CGDisplayBounds($0.id).contains(corner) }?.id ?? CGMainDisplayID()
            if setPosition(host, to: origin) {
                if move.map({ close(frame.origin, $0.applied) }) != true {
                    move = Move(application: application, window: host, nativeFrame: frame, nativeDisplay: native,
                                nativeBounds: CGDisplayBounds(native), applied: origin)
                }
                move?.applied = origin
            }
            scheduleRetry()
        }
    }

    private func close(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1 }

    private func restore() {
        // A lock or a revoked permission can outlive one refresh. Defer the guarded
        // restoration until the desktop and the original process are accessible again.
        guard let move, DisplayTopology.sessionActive, AXIsProcessTrusted() else { return }
        defer { self.move = nil }
        guard NotificationBannerAX.historyIsOpen(move.application) == false,
              let frame = windowFrame(move.window), close(frame.origin, move.applied) else { return }
        let screens = DisplayTopology.read().displays
        guard let screen = screens.first(where: { $0.id == move.nativeDisplay }) ??
                           screens.first(where: { $0.id == CGMainDisplayID() }) ?? screens.first else { return }
        let bounds = CGDisplayBounds(screen.id)
        let origin = CGPoint(x: bounds.maxX + move.nativeFrame.maxX - move.nativeBounds.maxX - frame.width,
                             y: bounds.minY + move.nativeFrame.minY - move.nativeBounds.minY)
        if !close(frame.origin, origin) { _ = setPosition(move.window, to: origin) }
    }

    func stop() {
        retry?.invalidate()
        retry = nil
        queued = false
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        restore()
        application = nil
        probe = NotificationBannerAX()
        pid = nil
        stack = NotificationStack()
    }
}
