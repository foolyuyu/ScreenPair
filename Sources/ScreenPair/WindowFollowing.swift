import AppKit
import ApplicationServices

/// Structural events identify newly presented windows. Reusing an existing window needs
/// an attributable action; pointer movement by itself never initiates a window move.
final class WindowFollowing {
    private typealias Action = WindowActions.Action
    private typealias Route = WindowActions.Route
    private typealias Source = WindowActions.Source
    private typealias Result = WindowActions.Result
    private let actions = WindowActions()
    private let mover: WindowMover
    private let excluded: (String) -> Bool
    private let interaction: InteractionDisplay
    private let selectedWindow: () -> (app: NSRunningApplication, window: AXUIElement?)?
    private let events = WindowEvents()
    private lazy var dialogs = PresentedDialogs { [weak self] owner in self?.displayForDialog(owner) }
    var dock = true
    var withinApps = true
    var fromFinder = true
    var followAppSwitch = false
    var pendingLayout: (AXUIElement) -> Bool = { _ in false }
    /// Offered every new window no operation accounts for, before it follows the pointer.
    var layoutPlacement: ((AXUIElement, @escaping () -> Void) -> Bool)?
    var geometryChanged: ((pid_t, AXUIElement) -> Void)? {
        get { events.geometryChanged }
        set { events.geometryChanged = newValue }
    }
    private var monitoringSince = Date.distantFuture
    private var enabled = false
    private var recent: [(result: Result, time: TimeInterval, display: CGDirectDisplayID)] = []
    private var retry: DispatchWorkItem?
    private var presented = [AXUIElement: (pid: pid_t, time: TimeInterval)]()
    // Keep an unclaimed creation eligible for the existing short action-replay window.
    private var unclaimed = Set<AXUIElement>()
    private var activation: (pid: pid_t, time: TimeInterval)?
    private var launches: [pid_t: TimeInterval] = [:]
    private var menuSource: (source: Source, display: CGDirectDisplayID)?
    private var pendingSwitch: (origin: pid_t, started: TimeInterval, display: CGDirectDisplayID, selection: pid_t?)?
    private struct DialogOrigin {
        let click: DisplayClick
        var allowed: Bool
        var released: TimeInterval?
    }
    private var dialogOrigin: DialogOrigin?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// `excluded` only narrows following to fixture apps in tests.
    init(mover: WindowMover, excluded: @escaping (String) -> Bool = { _ in false }, interaction: InteractionDisplay = InteractionDisplay(),
         selectedWindow: @escaping () -> (NSRunningApplication, AXUIElement?)? = {
             guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular else { return nil }
             return (app, elementAttribute(applicationElement(app.processIdentifier), kAXFocusedWindowAttribute))
         }) {
        self.mover = mover
        self.excluded = excluded
        self.interaction = interaction
        self.selectedWindow = selectedWindow
        events.received = { [weak self] pid, element, notification in self?.received(pid, element, notification) }
    }

    func setMonitoring(_ on: Bool, applications: [NSRunningApplication]? = nil) {
        guard enabled != on else { return }
        enabled = on
        if on {
            monitoringSince = Date()
            dialogs.alreadyHandled = { [weak self] window in
                guard let self else { return true }
                return self.presented[window] != nil || self.pendingLayout(window)
            }
            dialogs.didPlace = { [weak self] pid, window in
                guard let self, self.events.watches(pid) else { return }
                self.presented[window] = (pid, self.now)
            }
            dialogs.start()
            let running = applications ?? NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            for app in running { watch(app) }
        } else {
            dialogs.stop()
            cancel()
            events.stop()
            presented.removeAll()
            unclaimed.removeAll()
        }
    }

    func watch(_ app: NSRunningApplication) {
        if enabled, app.activationPolicy != .prohibited, let id = app.bundleIdentifier, !excluded(id) { events.watch(app.processIdentifier) }
    }

    func launched(_ app: NSRunningApplication) {
        dialogs.wake()
        guard enabled, let bundle = app.bundleIdentifier, !excluded(bundle) else { return }
        watch(app)
        // Workspace may finish announcing a launch that predates this monitoring session.
        guard let date = app.launchDate, date >= monitoringSince else { return }
        let started = now
        launches[app.processIdentifier] = started
        // Some apps have already made their first window by the time AX starts listening.
        guard withinApps || layoutPlacement != nil, app.activationPolicy == .regular else { return }
        for delay in [0.12, 0.5, 1.4, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.enabled, self.withinApps || self.layoutPlacement != nil, !app.isTerminated,
                      self.launches[app.processIdentifier] == started else { return }
                self.watch(app)
                guard let screen = self.interaction.screen else { return }
                let ax = applicationElement(app.processIdentifier)
                let windows: [AXUIElement]
                if self.layoutPlacement != nil {
                    windows = attribute(ax, kAXWindowsAttribute) as? [AXUIElement] ?? []
                } else if app.isActive, let focused = elementAttribute(ax, kAXFocusedWindowAttribute) {
                    windows = [focused]
                } else { return }
                for window in windows where self.presented[window] == nil {
                    self.routeEvent(Result(pid: app.processIdentifier, element: window, kind: .created), on: displayID(screen))
                }
            }
        }
    }

    func terminated(_ pid: pid_t) {
        events.remove(pid)
        actions.forget(pid)
        launches.removeValue(forKey: pid)
        recent.removeAll { $0.result.pid == pid }
        unclaimed.subtract(presented.filter { $0.value.pid == pid }.keys)
        presented = presented.filter { $0.value.pid != pid }
        if menuSource?.source.pid == pid { menuSource = nil }
    }

    func activated(_ app: NSRunningApplication) {
        dialogs.wake()
        watch(app)
        resolveApplicationSwitch()
        guard enabled, let bundle = app.bundleIdentifier, app.activationPolicy == .regular, !excluded(bundle) else { return }
        activation = (app.processIdentifier, now)
        guard let action = actions.current, now - (action.released ?? action.started) <= 2 else { return }
        action.activated = app.processIdentifier
        replay()
        if action.released != nil { poll(action) }
    }

    func cancel() {
        dialogs.reset()
        mover.interruptRecalls()
        pendingSwitch = nil
        dialogOrigin = nil
        retry?.cancel()
        retry = nil
        actions.cancel()
        activation = nil
        launches.removeAll()
        recent.removeAll()
        menuSource = nil
    }

    func newInput(at time: TimeInterval) {
        mover.yieldRecallFocus()
        dialogs.wake()
        if dialogOrigin?.click.timestamp != time { dialogOrigin = nil }
        if let pendingSwitch, time >= pendingSwitch.started { self.pendingSwitch = nil }
        actions.newInput(at: time)
        prune()
    }

    func switchedApplication(from origin: pid_t, at time: TimeInterval, on display: CGDirectDisplayID? = nil) {
        guard enabled, followAppSwitch, now - time < 1, let id = display ?? interaction.screen.map(displayID) else { return }
        newInput(at: time)
        pendingSwitch = (origin, time, id, nil)
        resolveApplicationSwitch()
        // Workspace activation and the destination's focused AX window can arrive in either order.
        for delay in [0.06, 0.2, 0.55, 1.05] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                if self?.pendingSwitch?.started == time { self?.resolveApplicationSwitch() }
            }
        }
    }

    private func resolveApplicationSwitch() {
        guard let pending = pendingSwitch else { return }
        guard enabled, followAppSwitch, now - pending.started < 1 else { pendingSwitch = nil; return }
        guard let (app, window) = selectedWindow(), app.activationPolicy == .regular, !app.isTerminated,
              app.processIdentifier != pending.origin else { return }
        let pid = app.processIdentifier
        guard let bundle = app.bundleIdentifier, !excluded(bundle),
              pending.selection == nil || pending.selection == pid else { pendingSwitch = nil; return }
        pendingSwitch?.selection = pid
        guard let screen = screenWithID(pending.display), let window, processID(of: window) == pid,
              mover.move(window, to: screen, panels: true) else { return }
        presented[window] = (pid, now)
        pendingSwitch = nil
    }

    func cancelPress(_ click: DisplayClick) {
        if dialogOrigin?.click.timestamp == click.timestamp { dialogOrigin = nil }
        if let action = actions.records.last(where: { $0.started == click.timestamp }),
           case let .action(source) = action.route, let window = source.clickedWindow {
            mover.interruptRecall(of: window)
            presented[window] = (source.pid, now)
        }
        actions.cancelPress(at: click.timestamp)
    }

    func begin(_ click: DisplayClick) -> Bool {
        guard enabled, click.pid != getpid() else { return false }
        return begin(click, hit: click.dockItem == nil ? hitElement(at: click.point) : nil)
    }

    func begin(_ click: DisplayClick, hit: AXUIElement?) -> Bool {
        newInput(at: click.timestamp)
        guard enabled, click.pid != getpid() else { return false }
        let hitApp = hit.flatMap(processID).flatMap(NSRunningApplication.init(processIdentifier:))
        let eventApp = click.pid > 0 ? NSRunningApplication(processIdentifier: click.pid) : nil
        if click.button == 0 {
            let owner = eventApp?.bundleIdentifier ?? hitApp?.bundleIdentifier
            dialogOrigin = DialogOrigin(click: click, allowed: withinApps && owner.map { !excluded($0) } == true)
        }
        let captured = click.dockItem?.destination
        let fromDock = captured != nil || eventApp?.bundleIdentifier == "com.apple.dock" || hitApp?.bundleIdentifier == "com.apple.dock"
        let isCommandClick = click.flags.contains(.maskCommand)
        if fromDock {
            dialogOrigin?.allowed = false
            guard dock, click.button == 0, click.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift]).isEmpty else { return false }
            let target = captured ?? hit.flatMap(dockDestination) ?? .other
            switch target {
            case .application(let id):
                if !excluded(id) {
                    dialogOrigin?.allowed = true
                    arm(.application(id), display: click.display, since: click.timestamp)
                }
            case .document(let url):
                if let open = OpenTarget.forURL(url), !excluded(open.bundle) {
                    dialogOrigin?.allowed = true
                    arm(open.document == nil ? .application(open.bundle) : .open(open), display: click.display, since: click.timestamp)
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
        if allowHandoff, !isCommandClick, let hit = sameHit, let open = OpenTarget.from(hit: hit, finder: finderFile) {
            guard !excluded(open.bundle) else { dialogOrigin?.allowed = false; return inMenu }
            dialogOrigin?.allowed = true
            openTarget = open
        }
        if let openTarget, openTarget.document == nil {
            arm(.application(openTarget.bundle), display: click.display, since: click.timestamp)
            return inMenu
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
        if case let .application(bundle) = route {
            action.soleWindowAtPress = DockApplication(bundle: bundle)?.selectedWindow(onlyIfUnique: true)
        }
        if let activation, activation.time >= start, now - activation.time < 2 { action.activated = activation.pid }
        replay()
        return action
    }

    // A shortcut can present UI after the pointer moves. Do not claim focus changes
    // or enumerate windows for editing shortcuts that produce no new window.
    func command(in pid: pid_t, on display: CGDirectDisplayID, at time: TimeInterval) {
        guard enabled, withinApps else { return }
        newInput(at: time)
        guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier,
              pid != getpid(), app.activationPolicy != .prohibited, !excluded(bundle) else { return }
        let source = Source(pid: pid, protected: [], existing: nil, sheets: [], canHandOff: true, openTarget: nil)
        let action = actions.arm(.action(source), display: display, since: time)
        action.keyboardCommand = true
        action.released = time
        replay()
    }

    func opening(_ target: OpenTarget, on display: CGDirectDisplayID) {
        let time = now
        newInput(at: time)
        guard enabled, withinApps, !excluded(target.bundle) else { return }
        arm(target.document == nil ? .application(target.bundle) : .open(target), display: display, since: time)
        finishClick(at: time)
    }

    func finishClick(at time: TimeInterval? = nil) {
        if time == nil || dialogOrigin?.click.timestamp == time { dialogOrigin?.released = now }
        let action = time.flatMap { start in actions.records.last { $0.started == start } } ?? (time == nil ? actions.current : nil)
        guard let action, action.released == nil else { return }
        action.released = now
        prepareSelectedWindow(for: action)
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

    private func prepareSelectedWindow(for action: Action) {
        // A committed click on a single real window already identifies the result, even
        // while the Dock is activating its old Space. Multiple windows need selection evidence.
        guard action === actions.current else { return }
        let window: AXUIElement
        switch action.route {
        case .application(let bundle):
            guard !excluded(bundle), let app = DockApplication(bundle: bundle) else { return }
            // Once activation selected a different window its focused/main relationship wins.
            if app.isFrontmost, let selected = app.selectedWindow() { window = selected; break }
            guard let only = action.soleWindowAtPress ?? app.selectedWindow(onlyIfUnique: true) else { return }
            window = only
        case .restore(_, let exact):
            guard let exact, let pid = processID(of: exact), let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                  !excluded(bundle), attribute(exact, kAXMinimizedAttribute) as? Bool == true else { return }
            window = exact
        default: return
        }
        _ = recall(window, for: action)
    }

    private func prune() {
        let time = now
        actions.prune(at: time)
        launches = launches.filter { time - $0.value <= 12 }
        recent.removeAll { time - $0.time > 0.9 }
        unclaimed.formIntersection(recent.map { $0.result.element })
    }

    private func received(_ pid: pid_t, _ element: AXUIElement, _ notification: String) {
        if notification == kAXWindowMiniaturizedNotification || notification == kAXUIElementDestroyedNotification {
            presented.removeValue(forKey: element)
            unclaimed.remove(element)
            recent.removeAll { $0.result.element == element }
            return
        }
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
            guard withinApps || layoutPlacement != nil || !actions.records.isEmpty, let role = attribute(element, kAXRoleAttribute) as? String,
                  role == kAXWindowRole || role == kAXSheetRole else { return }
            kind = role == kAXSheetRole ? .sheet : .created
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification: kind = .focus
        default: return
        }
        let result = Result(pid: pid, element: element, kind: kind, focusChanged: kind == .focus)
        guard (kind != .focus || !actions.records.isEmpty), let screen = interaction.screen else { return }
        routeEvent(result, on: displayID(screen))
    }

    private func routeEvent(_ result: Result, on display: CGDirectDisplayID) {
        let time = now
        prune()
        let handled = dispatch(result, at: time, on: display)
        if (!handled || unclaimed.contains(result.element)), result.kind != .focus {
            // The app can post AXWindowCreated before the mouse hit test or workspace
            // activation has returned. Replay only against actions older than this event.
            if !recent.contains(where: { $0.result.element == result.element && $0.result.kind == result.kind }) {
                recent.append((result, time, display))
            }
            if recent.count > 24 { recent.removeFirst() }
            scheduleReplay()
        }
    }

    private func scheduleReplay() {
        guard retry == nil, !recent.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.retry = nil
            self?.replay()
            self?.scheduleReplay()
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func replay() {
        prune()
        let buffered = recent
        recent.removeAll()
        for entry in buffered {
            let handled = dispatch(entry.result, at: entry.time, on: entry.display)
            if !handled || unclaimed.contains(entry.result.element) { recent.append(entry) }
        }
    }

    private func menuEvent(_ pid: pid_t, selected: Bool) {
        guard enabled, withinApps, pid != getpid(), let owner = NSRunningApplication(processIdentifier: pid),
              owner.activationPolicy != .prohibited, let id = owner.bundleIdentifier, !excluded(id),
              let display = interaction.screen.map(displayID) else { return }
        if !selected {
            let app = applicationElement(pid)
            let origin = elementAttribute(app, kAXFocusedWindowAttribute).map { [$0] } ?? []
            menuSource = (Source(pid: pid, protected: origin, existing: windowSet(app),
                                sheets: origin.flatMap(sheetsOfWindow), canHandOff: true, openTarget: nil), display)
            return
        }
        let tracked = menuSource
        menuSource = nil
        if let action = actions.current, case let .action(source) = action.route, source.pid == pid,
           action.released.map({ now - $0 < (action.keyboardCommand ? 6 : 0.4) }) ?? true {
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

    private func recallApplication(_ bundle: String, for action: Action) -> Bool {
        guard action === actions.current, action.released != nil, !excluded(bundle) else { return false }
        if !action.delivered.isEmpty { return true }
        guard let app = DockApplication(bundle: bundle), app.isFrontmost, let window = app.selectedWindow() else { return false }
        return recall(window, for: action)
    }

    private func displayForDialog(_ owner: NSRunningApplication) -> CGDirectDisplayID? {
        guard enabled, let bundle = owner.bundleIdentifier, bundle != ScreenshotThumbnail.bundleID, bundle != NotificationBannerAX.bundleID, !excluded(bundle) else { return nil }
        let systemHost = owner.activationPolicy != .regular && bundle.hasPrefix("com.apple.") &&
            owner.bundleURL?.standardizedFileURL.path.hasPrefix("/System/") == true
        let time = now
        for action in actions.records.reversed() {
            guard let release = action.released, time - release <= 6, !action.superseded else { continue }
            let expected: String?
            switch action.route {
            case let .application(id): expected = id
            case let .open(open): expected = open.bundle
            case let .action(source):
                if source.pid == owner.processIdentifier { return action.sourceDisplay }
                expected = source.openTarget?.bundle ?? NSRunningApplication(processIdentifier: source.pid)?.bundleIdentifier
            case .restore: expected = nil
            }
            if let expected, !excluded(expected),
               bundle == expected || DockApplication(bundle: expected)?.owns(owner) == true { return action.sourceDisplay }
        }
        if systemHost {
            // The broker may present before the requested application starts. Prefer its
            // identifiable owner above, then the last committed action for an anonymous panel.
            if let origin = dialogOrigin, let release = origin.released, time - release <= 6 {
                return origin.allowed ? origin.click.display : nil
            }
            if let action = actions.current, let release = action.released, time - release <= 6 { return action.sourceDisplay }
        }
        return withinApps ? interaction.screen.map(displayID) : nil
    }

    private func recall(_ window: AXUIElement, for action: Action) -> Bool {
        if action.delivered.contains(window) { return true }
        guard action.released != nil, let pid = processID(of: window), let screen = screenWithID(action.sourceDisplay),
              mover.recall(window, to: screen) else { return false }
        action.delivered.insert(window)
        unclaimed.remove(window)
        presented[window] = (pid, now)
        return true
    }

    private func poll(_ action: Action) {
        guard let released = action.released, now - released < 8 else { return }
        if case let .application(bundle) = action.route {
            _ = recallApplication(bundle, for: action)
            return
        }
        guard let display = interaction.screen.map(displayID) else { return }
        if !action.superseded, case let .action(source) = action.route, let before = source.existing,
           let windows = windowSet(applicationElement(source.pid)) {
            for window in windows.subtracting(before) where !action.delivered.contains(window) {
                _ = dispatch(Result(pid: source.pid, element: window, kind: .created), at: now, on: display, only: action)
            }
        }
        guard action === actions.current, let front = NSWorkspace.shared.frontmostApplication,
              let focused = elementAttribute(applicationElement(front.processIdentifier), kAXFocusedWindowAttribute) else { return }
        let pid = front.processIdentifier
        // A first window may exist before a newly launched process accepts AX subscriptions.
        if let launch = launches[pid], launch >= action.started, action.activated == pid {
            _ = dispatch(Result(pid: pid, element: focused, kind: .created), at: now, on: display, only: action)
        }
        _ = dispatch(Result(pid: pid, element: focused, kind: .focus), at: now, on: display)
        if case let .action(source) = action.route, source.pid == front.processIdentifier, source.existing != nil {
            for sheet in sheetsOfWindow(focused) where !source.sheets.contains(sheet) {
                _ = dispatch(Result(pid: source.pid, element: sheet, kind: .sheet), at: now, on: display)
            }
        }
    }

    func offerToLayout(_ window: AXUIElement, kind: WindowActions.ResultKind, claimed: Bool,
                       fallback: @escaping () -> Void) -> Bool {
        guard !claimed else { return false }
        if pendingLayout(window) { return true }
        return kind == .created && layoutPlacement?(window, fallback) == true
    }

    /// Route the actual notified element first. No desktop-wide window snapshot, ordering,
    /// activation or hide/show round trip is needed for a creation or restoration.
    @discardableResult private func dispatch(_ result: Result, at observed: TimeInterval, on display: CGDirectDisplayID,
                                             only expected: Action? = nil) -> Bool {
        guard enabled, let owner = NSRunningApplication(processIdentifier: result.pid),
              let bundle = owner.bundleIdentifier, bundle != ScreenshotThumbnail.bundleID, bundle != NotificationBannerAX.bundleID, !excluded(bundle) else { return false }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let focused = result.kind == .focus && front == result.pid &&
            elementAttribute(applicationElement(result.pid), kAXFocusedWindowAttribute) == result.element
        let action = actions.recipient(for: result, bundle: bundle, front: front, focused: focused, at: observed)
        if let expected, expected !== action { return false }
        if let action {
            switch action.route {
            case .application(let bundle):
                return recallApplication(bundle, for: action)
            case .restore:
                return recall(result.element, for: action)
            default: break
            }
        }
        if action == nil {
            guard owner.activationPolicy == .regular, result.kind != .focus,
                  result.kind != .restored || dock else { return false }
        }
        if action?.delivered.contains(result.element) == true { return true }
        let lateClaim = action != nil && unclaimed.contains(result.element)
        if let previous = presented[result.element], !lateClaim, result.kind != .focus || (action?.started ?? .infinity) <= previous.time {
            action?.delivered.insert(result.element)
            return true
        }
        let target = result.kind == .sheet ? parentWindow(of: result.element) : result.element
        guard let target else { return false }
        if offerToLayout(target, kind: result.kind, claimed: action != nil, fallback: { [weak self] in
            guard let self, self.enabled, self.withinApps, !owner.isTerminated, !owner.isHidden,
                  owner.isActive || windowIsOnScreen(target, pid: result.pid), let screen = screenWithID(display) else { return }
            _ = self.mover.move(target, to: screen, panels: true)
        }) {
            if result.kind == .created { unclaimed.insert(result.element) }
            presented[result.element] = (result.pid, observed)
            return true
        }
        guard action != nil || (withinApps && !owner.isHidden) else { return false }
        let firstDisplay = action?.sourceDisplay ?? recent.first { $0.result.element == result.element }?.display ?? display
        guard let screen = screenWithID(firstDisplay),
              action != nil || owner.isActive || windowIsOnScreen(target, pid: result.pid),
              mover.move(target, to: screen, panels: true) else { return false }
        if action == nil, result.kind == .created { unclaimed.insert(result.element) }
        else { unclaimed.remove(result.element) }
        presented[result.element] = (result.pid, observed)
        action?.delivered.insert(result.element)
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
