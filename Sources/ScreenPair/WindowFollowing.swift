import AppKit
import ApplicationServices

/// Only an attributable result can consume a click. Passive focus changes in other apps never
/// inherit the remembered screen just because the pointer or the keyboard focus changed.
final class WindowFollowing {
    private typealias Action = WindowActions.Action
    private typealias Route = WindowActions.Route
    private typealias Source = WindowActions.Source
    private typealias Result = WindowActions.Result
    private let actions = WindowActions()
    private let mover: WindowMover
    private let excluded: (String) -> Bool
    private let events = WindowEvents()
    var dock = true
    var withinApps = true
    var fromFinder = true
    private var enabled = false
    private var recent: [(result: Result, time: TimeInterval)] = []
    private var activation: (pid: pid_t, time: TimeInterval)?
    private var launches: [pid_t: TimeInterval] = [:]
    private var menuSource: (source: Source, display: CGDirectDisplayID)?
    var commandDisplay: (() -> CGDirectDisplayID?)?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(mover: WindowMover, excluded: @escaping (String) -> Bool) {
        self.mover = mover
        self.excluded = excluded
        events.received = { [weak self] pid, element, notification in self?.received(pid, element, notification) }
    }

    func setMonitoring(_ on: Bool, applications: [NSRunningApplication]? = nil) {
        guard enabled != on else { return }
        enabled = on
        if on {
            let running = applications ?? NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            for app in running { watch(app) }
        } else {
            cancel()
            events.stop()
        }
    }

    func watch(_ app: NSRunningApplication) {
        if enabled, app.activationPolicy != .prohibited, let id = app.bundleIdentifier, !excluded(id) { events.watch(app.processIdentifier) }
    }

    func launched(_ app: NSRunningApplication) {
        guard enabled, let bundle = app.bundleIdentifier, !excluded(bundle) else { return }
        launches[app.processIdentifier] = now
        watch(app)
    }

    func terminated(_ pid: pid_t) {
        events.remove(pid)
        actions.forget(pid)
        launches.removeValue(forKey: pid)
        recent.removeAll { $0.result.pid == pid }
        if menuSource?.source.pid == pid { menuSource = nil }
    }

    func activated(_ app: NSRunningApplication) {
        watch(app)
        guard enabled, let bundle = app.bundleIdentifier, app.activationPolicy == .regular, !excluded(bundle) else { return }
        activation = (app.processIdentifier, now)
        guard let action = actions.current, now - (action.released ?? action.started) <= 2 else { return }
        action.activated = app.processIdentifier
        replay()
        if action.released != nil { poll(action) }
    }

    func cancel() {
        actions.cancel()
        activation = nil
        launches.removeAll()
        recent.removeAll()
        menuSource = nil
    }

    func newInput(at time: TimeInterval) {
        actions.newInput(at: time)
        prune()
    }

    func cancelPress(_ click: DisplayClick) {
        actions.cancelPress(at: click.timestamp)
    }

    func begin(_ click: DisplayClick) -> Bool {
        guard enabled, click.pid != getpid() else { return false }
        return begin(click, hit: hitElement(at: click.point))
    }

    func begin(_ click: DisplayClick, hit: AXUIElement?) -> Bool {
        newInput(at: click.timestamp)
        guard enabled, click.pid != getpid() else { return false }
        let hitApp = hit.flatMap(processID).flatMap(NSRunningApplication.init(processIdentifier:))
        let eventApp = click.pid > 0 ? NSRunningApplication(processIdentifier: click.pid) : nil
        let fromDock = eventApp?.bundleIdentifier == "com.apple.dock" || hitApp?.bundleIdentifier == "com.apple.dock"
        let isCommandClick = click.flags.contains(.maskCommand)
        if fromDock {
            guard dock, click.button == 0, !isCommandClick, !click.flags.contains(.maskControl) else { return false }
            let target = hit.flatMap(dockDestination) ?? .other
            switch target {
            case .application(let id):
                if !excluded(id) { arm(.application(id), display: click.display, since: click.timestamp) }
            case .document(let url):
                if let open = OpenTarget.forURL(url), !excluded(open.bundle) {
                    arm(.open(open), display: click.display, since: click.timestamp)
                }
            case .restore(let window):
                arm(.restore(events.minimized, exact: window), display: click.display, since: click.timestamp)
            case .other:
                // The tile may already have disappeared by the time AX hit-testing runs.
                arm(.restore(events.minimized, exact: nil), display: click.display, since: click.timestamp)
            }
            return false
        }

        // The CG event still identifies the owner when a transient command menu has closed.
        let owner = eventApp?.activationPolicy == .regular ? eventApp : hitApp
        guard let owner, owner.processIdentifier != getpid(), let id = owner.bundleIdentifier, !excluded(id) else { return false }
        let sameHit = hitApp?.processIdentifier == owner.processIdentifier ? hit : nil
        let role = sameHit.flatMap { attribute($0, kAXRoleAttribute) as? String }
        let menuRoles = [kAXMenuRole, kAXMenuItemRole, kAXMenuBarItemRole, kAXMenuBarRole]
        let inMenu = role.map(menuRoles.contains) == true
        guard owner.activationPolicy == .regular || (owner.activationPolicy == .accessory &&
            (inMenu || sameHit.flatMap { elementAttribute($0, kAXWindowAttribute) } != nil)) else { return false }

        let finderFile = id == "com.apple.finder" && click.count == 2
        let allowHandoff = finderFile ? fromFinder : withinApps
        var openTarget: OpenTarget?
        if allowHandoff, !isCommandClick, let hit = sameHit, let open = OpenTarget.from(hit: hit, finder: finderFile),
           !excluded(open.bundle) {
            openTarget = open
        }
        guard withinApps else {
            if let openTarget, openTarget.bundle != id { arm(.open(openTarget), display: click.display, since: click.timestamp) }
            return inMenu
        }
        let ax = applicationElement(owner.processIdentifier)
        var protected: [AXUIElement] = []
        if let focused = elementAttribute(ax, kAXFocusedWindowAttribute) { protected.append(focused) }
        let clickedWindow = sameHit.flatMap { role == kAXWindowRole ? $0 : elementAttribute($0, kAXWindowAttribute) }
        if let clickedWindow, !protected.contains(clickedWindow) { protected.append(clickedWindow) }
        // A canvas, web view or custom control may expose neither a role nor a press action.
        // For an unnamed handoff, require both a new activation and a structural window result.
        let source = Source(pid: owner.processIdentifier, protected: protected, existing: windowSet(ax),
                            sheets: protected.flatMap(sheetsOfWindow), canHandOff: allowHandoff,
                            openTarget: openTarget, clickedWindow: clickedWindow,
                            wasFrontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier == owner.processIdentifier)
        events.watch(owner.processIdentifier)
        arm(.action(source), display: click.display, since: click.timestamp)
        return inMenu
    }

    @discardableResult private func arm(_ route: Route, display: CGDirectDisplayID, since start: TimeInterval) -> Action {
        let action = actions.arm(route, display: display, since: start)
        if let activation, activation.time >= start, now - activation.time < 2 { action.activated = activation.pid }
        replay()
        return action
    }

    func opening(_ target: OpenTarget, on display: CGDirectDisplayID) {
        let time = now
        newInput(at: time)
        guard enabled, withinApps, !excluded(target.bundle) else { return }
        arm(.open(target), display: display, since: time)
        finishClick(at: time)
    }

    func finishClick(at time: TimeInterval? = nil) {
        let action = time.flatMap { start in actions.records.last { $0.started == start } } ?? (time == nil ? actions.current : nil)
        guard let action, action.released == nil else { return }
        action.released = now
        prepareHiddenWindow(for: action)
        replay()
        poll(action)
        // AX notifications are the primary path. Some toolkits only update AXWindows.
        for delay in [0.06, 0.25, 0.75, 1.6, 3.2, 6.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak action] in
                guard let self, let action, self.actions.records.contains(where: { $0 === action }) else { return }
                if !self.recent.isEmpty { self.replay() }
                self.poll(action)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12.1) { [weak self] in self?.prune() }
    }

    private func prepareHiddenWindow(for action: Action) {
        // A hidden app with one window has an unambiguous destination before activation.
        // Do not unhide the process or change a window's minimized state to make it writable.
        guard action === actions.current, let screen = screenWithID(action.display) else { return }
        let window: AXUIElement
        switch action.route {
        case .application(let bundle):
            guard !excluded(bundle) else { return }
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            guard apps.count == 1, let app = apps.first, app.isHidden,
                  let windows = windowSet(applicationElement(app.processIdentifier)), windows.count == 1,
                  let only = windows.first else { return }
            window = only
        case .restore(_, let exact):
            guard let exact, let pid = processID(of: exact), let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                  !excluded(bundle), attribute(exact, kAXMinimizedAttribute) as? Bool == true else { return }
            window = exact
        default: return
        }
        // A toolkit can acknowledge a write but keep its old restore frame until it shows.
        // Leave the action armed so the presentation notification checks the actual position.
        _ = mover.move(window, to: screen, panels: true, allowMinimized: true)
    }

    private func prune() {
        let time = now
        actions.prune(at: time)
        launches = launches.filter { time - $0.value <= 12 }
        recent.removeAll { time - $0.time > 0.9 }
    }

    private func received(_ pid: pid_t, _ element: AXUIElement, _ notification: String) {
        if notification == kAXMenuClosedNotification {
            if menuSource?.source.pid == pid { menuSource = nil }
            return
        }
        if notification == kAXMenuOpenedNotification || notification == kAXMenuItemSelectedNotification {
            menuEvent(pid, selected: notification == kAXMenuItemSelectedNotification)
            return
        }
        let kind: WindowActions.ResultKind
        switch notification {
        case kAXWindowDeminiaturizedNotification: kind = .restored
        case kAXSheetCreatedNotification: kind = .sheet
        case kAXWindowCreatedNotification: kind = .created
        case kAXCreatedNotification:
            guard !actions.records.isEmpty, let role = attribute(element, kAXRoleAttribute) as? String,
                  role == kAXWindowRole || role == kAXSheetRole else { return }
            kind = role == kAXSheetRole ? .sheet : .created
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification: kind = .focus
        default: return
        }
        let result = Result(pid: pid, element: element, kind: kind, focusChanged: kind == .focus)
        let time = now
        prune()
        if !dispatch(result, at: time), kind != .focus {
            // The app can post AXWindowCreated before the mouse hit test or workspace
            // activation has returned. Replay only against actions older than this event.
            recent.append((result, time))
            if recent.count > 24 { recent.removeFirst() }
        }
    }

    private func replay() {
        prune()
        let buffered = recent
        recent.removeAll()
        for entry in buffered where !dispatch(entry.result, at: entry.time) { recent.append(entry) }
    }

    private func menuEvent(_ pid: pid_t, selected: Bool) {
        guard enabled, withinApps, pid != getpid(), let owner = NSRunningApplication(processIdentifier: pid),
              owner.activationPolicy != .prohibited, let id = owner.bundleIdentifier, !excluded(id),
              let display = commandDisplay?() else { return }
        if !selected {
            let app = applicationElement(pid)
            let origin = elementAttribute(app, kAXFocusedWindowAttribute).map { [$0] } ?? []
            menuSource = (Source(pid: pid, protected: origin, existing: windowSet(app),
                                 sheets: origin.flatMap(sheetsOfWindow), canHandOff: true, openTarget: nil), display)
            return
        }
        let tracked = menuSource
        menuSource = nil
        if let action = actions.current, case let .action(source) = action.route, source.pid == pid, action.display == display,
           action.released.map({ now - $0 < 0.4 }) ?? true {
            finishClick(at: action.started)
            return
        }
        // Keyboard menu selection may have no preceding AXMenuOpened notification.
        let selection = tracked.flatMap { $0.source.pid == pid ? $0 : nil }
        let time = now
        newInput(at: time)
        let origin = selection?.source ?? Source(pid: pid, protected: [], existing: nil, sheets: [], canHandOff: true, openTarget: nil)
        arm(.action(origin), display: selection?.display ?? display, since: time)
        finishClick(at: time)
    }

    private func poll(_ action: Action) {
        guard let released = action.released, now - released < 8, screenWithID(action.display) != nil else { return }
        if !action.superseded, case let .action(source) = action.route, let before = source.existing,
           let windows = windowSet(applicationElement(source.pid)) {
            for window in windows.subtracting(before) where !action.delivered.contains(window) {
                _ = dispatch(Result(pid: source.pid, element: window, kind: .created), at: now, only: action)
            }
        }
        guard action === actions.current, let front = NSWorkspace.shared.frontmostApplication,
              let focused = elementAttribute(applicationElement(front.processIdentifier), kAXFocusedWindowAttribute) else { return }
        let pid = front.processIdentifier
        // A first window may exist before a newly launched process accepts AX subscriptions.
        if let launch = launches[pid], launch >= action.started, action.activated == pid {
            _ = dispatch(Result(pid: pid, element: focused, kind: .created), at: now, only: action)
        }
        _ = dispatch(Result(pid: pid, element: focused, kind: .focus), at: now)
        if case let .action(source) = action.route, source.pid == front.processIdentifier, source.existing != nil {
            for sheet in sheetsOfWindow(focused) where !source.sheets.contains(sheet) {
                _ = dispatch(Result(pid: source.pid, element: sheet, kind: .sheet), at: now)
            }
        }
    }

    /// Route the actual notified element first. No desktop-wide window snapshot, ordering,
    /// activation or hide/show round trip is needed for a creation or restoration.
    @discardableResult private func dispatch(_ result: Result, at observed: TimeInterval, only expected: Action? = nil) -> Bool {
        guard !actions.records.isEmpty, let owner = NSRunningApplication(processIdentifier: result.pid),
              let bundle = owner.bundleIdentifier, !excluded(bundle) else { return false }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let focused = result.kind == .focus && front == result.pid &&
            elementAttribute(applicationElement(result.pid), kAXFocusedWindowAttribute) == result.element
        guard let action = actions.recipient(for: result, bundle: bundle, front: front, focused: focused, at: observed),
              expected == nil || expected === action else { return false }
        if action.delivered.contains(result.element) { return true }
        let target = result.kind == .sheet ? parentWindow(of: result.element) : result.element
        guard let target, let screen = screenWithID(action.display),
              mover.move(target, to: screen, panels: true) else { return false }
        action.delivered.insert(result.element)
        return true
    }
}

private func windowSet(_ application: AXUIElement) -> Set<AXUIElement>? {
    (attribute(application, kAXWindowsAttribute) as? [AXUIElement]).map(Set.init)
}

private func sheetsOfWindow(_ window: AXUIElement) -> [AXUIElement] {
    let children = attribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return children.filter { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }
}

private func parentWindow(of sheet: AXUIElement) -> AXUIElement? {
    if let window = elementAttribute(sheet, kAXWindowAttribute), !CFEqual(window, sheet),
       attribute(window, kAXRoleAttribute) as? String == kAXWindowRole { return window }
    var parent = elementAttribute(sheet, kAXParentAttribute)
    for _ in 0..<5 {
        guard let node = parent else { return nil }
        if attribute(node, kAXRoleAttribute) as? String == kAXWindowRole { return node }
        parent = elementAttribute(node, kAXParentAttribute)
    }
    return nil
}
