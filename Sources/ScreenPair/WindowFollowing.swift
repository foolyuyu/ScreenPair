import AppKit
import ApplicationServices

/// Only an attributable result can consume a click. Passive focus changes in other apps never
/// inherit the remembered screen just because the pointer or the keyboard focus changed.
final class WindowFollowing {
    struct Source {
        let pid: pid_t
        let protected: [AXUIElement]
        let existing: Set<AXUIElement>?
        let sheets: [AXUIElement]
        let canHandOff: Bool
        let openTarget: OpenTarget?

        func accepts(_ result: Result, bundle: String, focused: Bool, front: pid_t?, activated: pid_t?, age: TimeInterval) -> Bool {
            if result.pid == pid {
                switch result.kind {
                case .focus: return focused && age <= 3 && !protected.contains(result.element)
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
    private enum Route {
        case application(String), restore(Set<AXUIElement>), open(OpenTarget), action(Source)
    }
    enum ResultKind { case focus, created, restored, sheet }
    struct Result {
        let pid: pid_t
        let element: AXUIElement
        let kind: ResultKind

        func matches(_ target: OpenTarget, focused: Bool, activated: pid_t?) -> Bool {
            guard focused || kind == .created else { return false }
            if target.isWebLink, focused, activated == pid { return true }
            return target.accepts(element)
        }
    }

    private let mover: WindowMover
    private let excluded: (String) -> Bool
    private let events = WindowEvents()
    var dock = true
    var withinApps = true
    var fromFinder = true
    private var enabled = false
    private var route: Route?
    private var destination: CGDirectDisplayID?
    private var released = false
    private var generation = 0
    private var deadline: TimeInterval = 0
    private var beganAt: TimeInterval = 0
    private var releasedAt: TimeInterval = 0
    private var activatedPID: pid_t?
    private var results: [Result] = []
    private var delivered: [AXUIElement: TimeInterval] = [:]
    private var recent: [(Result, TimeInterval)] = []
    private var menuSource: Source?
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
            recent.removeAll()
            menuSource = nil
        }
    }

    func watch(_ app: NSRunningApplication) {
        if enabled, app.activationPolicy != .prohibited, let id = app.bundleIdentifier, !excluded(id) { events.watch(app.processIdentifier) }
    }

    func terminated(_ pid: pid_t) { events.remove(pid) }

    func activated(_ app: NSRunningApplication) {
        watch(app)
        guard let route, let bundle = app.bundleIdentifier, app.activationPolicy == .regular else { return }
        let elapsed = now - (released ? releasedAt : beganAt)
        let expected: Bool
        switch route {
        case .open(let target): expected = target.bundle == bundle
        case .application(let id): expected = id == bundle
        case .action(let source):
            expected = source.openTarget?.bundle == bundle
            if source.pid != app.processIdentifier, excluded(bundle) || (!expected && (!source.canHandOff || elapsed > 2)) {
                cancel()
                return
            }
        case .restore: expected = false
        }
        guard now <= deadline, !excluded(bundle), expected || elapsed <= 2 else { return }
        activatedPID = app.processIdentifier
        check()
    }

    func cancel() {
        generation &+= 1
        route = nil
        destination = nil
        released = false
        activatedPID = nil
        results.removeAll()
        delivered.removeAll()
    }

    func begin(_ click: DisplayClick) -> Bool {
        guard enabled else { return false }
        return begin(click, hit: hitElement(at: click.point))
    }

    func begin(_ click: DisplayClick, hit: AXUIElement?) -> Bool {
        cancel()
        guard enabled else { return false }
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
            case .restore, .other:
                // The tile may already have disappeared by the time AX hit-testing runs.
                arm(.restore(events.minimized), display: click.display, since: click.timestamp)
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
           open.bundle != id, !excluded(open.bundle) {
            openTarget = open
        }
        guard withinApps else {
            if let openTarget { arm(.open(openTarget), display: click.display, since: click.timestamp) }
            return inMenu
        }
        let ax = applicationElement(owner.processIdentifier)
        var protected: [AXUIElement] = []
        if let focused = elementAttribute(ax, kAXFocusedWindowAttribute) { protected.append(focused) }
        if let hit = sameHit {
            let window = role == kAXWindowRole ? hit : elementAttribute(hit, kAXWindowAttribute)
            if let window, !protected.contains(window) { protected.append(window) }
        }
        // A menu command can be on a screen with no window of its own.
        let actionable = inMenu || [kAXButtonRole, kAXPopUpButtonRole, NSAccessibility.Role.link.rawValue].contains(role ?? "") ||
            sameHit.map(supportsPress) == true
        // A link can open a host-owned player or a browser. Keep both possibilities until
        // an actual window or an application activation identifies the destination.
        let source = Source(pid: owner.processIdentifier, protected: protected, existing: windowSet(ax),
                            sheets: protected.flatMap(sheetsOfWindow), canHandOff: allowHandoff && actionable,
                            openTarget: openTarget)
        events.watch(owner.processIdentifier)
        arm(.action(source), display: click.display, since: click.timestamp)
        return inMenu
    }

    private func arm(_ route: Route, display: CGDirectDisplayID, since start: TimeInterval) {
        self.route = route
        destination = display
        beganAt = start
        deadline = now + 10
        for (result, time) in recent where time >= start && now - time < 0.75 { append(result) }
    }

    /// App-owned UI can supply the exact target before asking LaunchServices to open a file.
    func opening(_ target: OpenTarget, on display: CGDirectDisplayID) {
        cancel()
        guard enabled, withinApps, !excluded(target.bundle) else { return }
        arm(.open(target), display: display, since: now)
        finishClick()
    }

    func finishClick() {
        guard route != nil, !released else { return }
        released = true
        releasedAt = now
        deadline = releasedAt + 8
        let epoch = generation
        check()
        for delay in [0.12, 0.35, 0.8, 1.6, 3.2, 5.5, 7.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                if let self, self.generation == epoch { self.check() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.1) { [weak self] in
            guard let self, self.generation == epoch else { return }
            // An attributed creation can arrive after loading. Keep its source until the next
            // click, but stop polling and accepting arbitrary changes of keyboard focus.
            if case .action = self.route {
                self.results.removeAll()
            } else { self.cancel() }
        }
    }

    private func received(_ pid: pid_t, _ element: AXUIElement, _ notification: String) {
        if notification == kAXMenuOpenedNotification || notification == kAXMenuItemSelectedNotification {
            menuEvent(pid, selected: notification == kAXMenuItemSelectedNotification)
            return
        }
        let kind: ResultKind
        switch notification {
        case kAXWindowDeminiaturizedNotification: kind = .restored
        case kAXSheetCreatedNotification: kind = .sheet
        case kAXWindowCreatedNotification: kind = .created
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification: kind = .focus
        default: return
        }
        let result = Result(pid: pid, element: element, kind: kind)
        if kind != .focus {
            recent.removeAll { now - $0.1 > 0.75 }
            recent.append((result, now))
            if recent.count > 12 { recent.removeFirst() }
        }
        guard let route else { return }
        if now > deadline {
            guard case let .action(source) = route, source.pid == pid, kind == .created || kind == .sheet,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            check(late: result)
            let epoch = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                if let self, epoch == self.generation { self.check(late: result) }
            }
            return
        }
        append(result)
        check()
    }

    private func menuEvent(_ pid: pid_t, selected: Bool) {
        guard enabled, withinApps, let owner = NSRunningApplication(processIdentifier: pid),
              owner.activationPolicy != .prohibited, let id = owner.bundleIdentifier, !excluded(id), pid != getpid() else { return }
        if !selected {
            let origin = elementAttribute(applicationElement(pid), kAXFocusedWindowAttribute).map { [$0] } ?? []
            menuSource = Source(pid: pid, protected: origin, existing: windowSet(applicationElement(pid)),
                                sheets: origin.flatMap(sheetsOfWindow), canHandOff: true, openTarget: nil)
        } else if let source = menuSource, source.pid == pid, let display = commandDisplay?() {
            menuSource = nil
            if case let .action(active) = route, active.pid == pid, destination == display, now <= deadline {
                if !released { finishClick() }
                return
            }
            cancel()
            arm(.action(source), display: display, since: now)
            finishClick()
        }
    }

    private func append(_ result: Result) {
        if !results.contains(where: { $0.kind == result.kind && CFEqual($0.element, result.element) }) {
            results.append(result)
            if results.count > 24 { results.removeFirst() }
        }
    }

    private func check(late: Result? = nil) {
        guard released, let route, late != nil || now <= deadline,
              let screen = NSScreen.screens.first(where: { displayID($0) == destination }) else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let focused = front.flatMap { elementAttribute(applicationElement($0.processIdentifier), kAXFocusedWindowAttribute) }
        if let late, late.pid != front?.processIdentifier { return }
        var candidates = late.map { [$0] } ?? results
        // Some apps add an unfocused panel to AXWindows without emitting AXWindowCreated.
        // Only the difference from a successful pre-action snapshot is evidence of a new window.
        if late == nil, case let .action(source) = route, let before = source.existing,
           let current = windowSet(applicationElement(source.pid)) {
            for window in current.subtracting(before) { candidates.append(Result(pid: source.pid, element: window, kind: .created)) }
        }
        if late == nil, let front, let focused {
            candidates.append(Result(pid: front.processIdentifier, element: focused, kind: .focus))
            if case let .action(source) = route, front.processIdentifier == source.pid {
                for sheet in sheetsOfWindow(focused) where !source.sheets.contains(sheet) {
                    candidates.append(Result(pid: front.processIdentifier, element: sheet, kind: .sheet))
                }
            }
        }
        for result in candidates {
            guard let owner = NSRunningApplication(processIdentifier: result.pid), let bundle = owner.bundleIdentifier,
                  !excluded(bundle) else { continue }
            if let first = delivered[result.element], now - first > 0.9 { continue }
            let isFocused = result.pid == front?.processIdentifier && focused.map { CFEqual($0, result.element) } == true
            switch route {
            case .application(let id):
                guard bundle == id, delivered.isEmpty || delivered[result.element] != nil,
                      isFocused || result.kind == .restored else { continue }
            case .restore(let minimized):
                guard delivered.isEmpty || delivered[result.element] != nil,
                      result.kind == .restored || (isFocused && minimized.contains(result.element)) else { continue }
            case .open(let open):
                guard bundle == open.bundle, delivered.isEmpty || delivered[result.element] != nil,
                      result.matches(open, focused: isFocused, activated: activatedPID) else { continue }
            case .action(let origin):
                guard origin.accepts(result, bundle: bundle, focused: isFocused, front: front?.processIdentifier,
                                     activated: activatedPID, age: now - releasedAt) else { continue }
            }
            let target = result.kind == .sheet ? parentWindow(of: result.element) : result.element
            guard let target, mover.move(target, to: screen, panels: true) else { continue }
            if delivered[result.element] == nil { delivered[result.element] = now }
        }
    }

}

private func supportsPress(_ element: AXUIElement) -> Bool {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return false }
    return (names as? [String])?.contains(kAXPressAction) == true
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
