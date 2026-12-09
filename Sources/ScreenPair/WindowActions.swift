import AppKit

final class WindowActions {
    struct Source {
        let pid: pid_t
        let protected: [AXUIElement]
        let existing: Set<AXUIElement>?
        let sheets: [AXUIElement]
        let canHandOff: Bool
        let openTarget: OpenTarget?
        var clickedWindow: AXUIElement?
        var wasFrontmost = false

        func accepts(_ result: Result, bundle: String, focused: Bool, front: pid_t?, activated: pid_t?, age: TimeInterval) -> Bool {
            if result.pid == pid {
                switch result.kind {
                case .focus:
                    guard focused, age <= 3, clickedWindow != result.element else { return false }
                    if !protected.contains(result.element) { return true }
                    // A control can reuse a sibling that was already focused when the click
                    // began. An actual subsequent focus notification distinguishes it from
                    // repeatedly reading an unchanged AXFocusedWindow during recovery.
                    if let clickedWindow, clickedWindow != result.element, wasFrontmost, result.focusChanged { return true }
                    return openTarget?.bundle == bundle && openTarget?.matchesDocument(of: result.element) == true
                case .sheet: return !sheets.contains(result.element)
                case .created, .restored: return true
                }
            }
            if let openTarget, openTarget.bundle == bundle {
                return (activated == result.pid || result.kind == .created) &&
                    result.matches(openTarget, focused: focused, activated: activated)
            }
            return canHandOff && activated == result.pid && front == result.pid &&
                (result.kind == .created || result.kind == .restored)
        }
    }
    enum Route {
        case application(String), restore(Set<AXUIElement>, exact: AXUIElement?), open(OpenTarget), action(Source)
    }
    enum ResultKind { case focus, created, restored, sheet }
    struct Result {
        let pid: pid_t
        let element: AXUIElement
        let kind: ResultKind
        var focusChanged = false

        func matches(_ target: OpenTarget, focused: Bool, activated: pid_t?) -> Bool {
            guard focused || kind == .created else { return false }
            if target.isWebLink, focused, activated == pid { return true }
            return target.accepts(element)
        }
    }

    /// A result can arrive after a click in another application. Only the current action
    /// may claim ambiguous evidence such as a focus change or an unnamed handoff.
    final class Action {
        let route: Route
        let sourceDisplay: CGDirectDisplayID
        let started: TimeInterval
        var released: TimeInterval?
        var activated: pid_t?
        var superseded = false
        var delivered = Set<AXUIElement>()
        init(_ route: Route, display: CGDirectDisplayID, started: TimeInterval) {
            self.route = route
            self.sourceDisplay = display
            self.started = started
        }
    }
    private(set) var records: [Action] = []
    private var lastInput: TimeInterval = 0
    var current: Action? { records.last { $0.started == lastInput } }

    func newInput(at time: TimeInterval) { lastInput = max(lastInput, time) }

    func cancel() { records.removeAll() }

    func cancelPress(at time: TimeInterval) {
        records.removeAll { $0.started == time && $0.released == nil }
    }

    func forget(_ pid: pid_t) {
        records.removeAll {
            if case let .action(source) = $0.route { return source.pid == pid }
            return false
        }
    }

    func prune(at time: TimeInterval) {
        let latest = current
        records.removeAll { $0 !== latest && time - ($0.released ?? $0.started) > 12 }
    }

    @discardableResult func arm(_ route: Route, display: CGDirectDisplayID, since start: TimeInterval) -> Action {
        newInput(at: start)
        let action = Action(route, display: display, started: start)
        if case let .action(source) = route {
            records.removeAll {
                guard case let .action(old) = $0.route, old.pid == source.pid else { return false }
                if $0.started > start { action.superseded = true; return false }
                $0.superseded = true
                return old.openTarget == nil
            }
        }
        records.append(action)
        if records.count > 12 { records.removeFirst() }
        return action
    }

    // Stronger evidence wins. Equally plausible older opens on different screens
    // cannot identify a document unless the application supplies further evidence.
    private enum Evidence: Int { case none, owner, activation, destination, document, window }

    func recipient(for result: Result, bundle: String, front: pid_t?, focused: Bool, at time: TimeInterval) -> Action? {
        // A banner click may open a normal app, but only the banner rule may place
        // Notification Center itself. Its history and widgets share the same process.
        guard bundle != NotificationBannerAX.bundleID else { return nil }
        var winner: Action?
        var best = Evidence.none
        var ambiguous = false
        for action in records.reversed() where action.started <= time {
            if time - (action.released ?? action.started) > 12 {
                guard action === current, action.released != nil, case let .action(source) = action.route,
                      result.pid == source.pid, front == source.pid, result.kind == .created || result.kind == .sheet else { continue }
            }
            let evidence = match(action, result: result, bundle: bundle, front: front, focused: focused, at: time)
            if evidence.rawValue > best.rawValue {
                best = evidence
                winner = action
                ambiguous = false
            } else if evidence != .none, evidence == best, winner !== current, winner?.sourceDisplay != action.sourceDisplay {
                ambiguous = true
            }
        }
        return ambiguous ? nil : winner
    }

    private func match(_ action: Action, result: Result, bundle: String, front: pid_t?, focused: Bool, at time: TimeInterval) -> Evidence {
        let latest = action === current
        let age = time - (action.released ?? action.started)
        switch action.route {
        case .action(let source):
            if action.superseded {
                guard let target = source.openTarget, target.bundle == bundle, result.kind == .created,
                      target.matchesDocument(of: result.element) else { return .none }
                return .document
            }
            if result.kind == .focus {
                guard latest, action.released != nil,
                      source.pid != result.pid || !source.protected.isEmpty else { return .none }
            }
            if action.released == nil, source.pid != result.pid || result.kind == .focus { return .none }
            if source.pid != result.pid, !latest, source.openTarget?.bundle != bundle { return .none }
            guard source.accepts(result, bundle: bundle, focused: focused, front: front,
                                 activated: action.activated, age: age) else { return .none }
            if let target = source.openTarget, target.bundle == bundle {
                if target.matchesDocument(of: result.element) { return .document }
                if source.pid != result.pid { return .destination }
            }
            if source.pid == result.pid { return .owner }
            return age <= 2 ? .activation : .none
        case .application(let id):
            guard latest || result.kind == .created, action.released != nil, bundle == id,
                  action.delivered.isEmpty || action.delivered.contains(result.element),
                  focused || result.kind == .restored || result.kind == .created else { return .none }
            return latest ? .destination : .owner
        case .restore(let minimized, let exact):
            if let exact, exact != result.element { return .none }
            let known = exact != nil || minimized.contains(result.element)
            guard latest || exact != nil, action.delivered.isEmpty || action.delivered.contains(result.element),
                  action.released != nil || known,
                  result.kind == .restored || (focused && known) else { return .none }
            return known ? .window : .activation
        case .open(let target):
            guard bundle == target.bundle, action.released != nil,
                  action.delivered.isEmpty || action.delivered.contains(result.element),
                  latest || result.kind == .created,
                  result.matches(target, focused: focused, activated: action.activated) else { return .none }
            return target.matchesDocument(of: result.element) ? .document : (latest ? .destination : .owner)
        }
    }
}
