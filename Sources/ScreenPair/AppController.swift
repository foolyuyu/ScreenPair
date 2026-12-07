import AppKit
import ApplicationServices
import OSLog
import ServiceManagement

@MainActor final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let prefs = UserDefaults.standard
    private let finder = WindowMover()
    private lazy var following = WindowFollowing(mover: finder, excluded: isExcluded)
    private lazy var layout = LayoutRestore(excluded: isExcluded)
    private let interaction = InteractionDisplay()
    private let screenshots = Screenshots()
    private let shortcuts = ScreenshotShortcuts()
    private let menu = NSMenu()
    private var item: NSStatusItem?
    private var notice: NSAlert?
    private var lastRegularApp: NSRunningApplication?
    private var shortcutIssue: String?
    private struct ScreenGeometry: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat
    }
    private var desktop: [ScreenGeometry] = []
    private var menuDisplay: CGDirectDisplayID?
    private var lastTrust: Bool?
    private var lastStatus: String?
    private let statusLog = Logger(subsystem: "io.github.foolyuyu.ScreenPair", category: "status")
    private var sleeping = false
    private var refreshTimer: Timer?

    private enum Key {
        static let paused = "windowRulesPaused"
        static let dock = "followDock"
        static let within = "followAppWindows"
        static let finder = "followFinderDocuments"
        static let restore = "restoreLayouts"
        static let exclusions = "excludedApplications"
        static let hotkeys = "screenshotShortcuts"
    }

    private var exclusions: [String: String] { prefs.dictionary(forKey: Key.exclusions) as? [String: String] ?? [:] }
    private func isExcluded(_ id: String) -> Bool { exclusions[id] != nil }
    private var desiredMode: ShortcutMode {
        ShortcutMode(rawValue: prefs.string(forKey: Key.hotkeys) ?? "") ?? .off
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Bound AX queries even for elements returned by hit testing in an unresponsive app.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.18)
        prefs.register(defaults: [Key.dock: true, Key.within: true, Key.finder: true, Key.restore: true])
        let barItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        barItem.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "ScreenPair 双屏设置")
        barItem.button?.toolTip = "ScreenPair · 双屏设置"
        menu.delegate = self
        menu.autoenablesItems = false
        barItem.menu = menu
        item = barItem
        shortcuts.bind(to: interaction) { [weak self] command, display, time in
            self?.takeShot(command, on: display, at: time)
        }
        screenshots.errorHandler = { [weak self] error, display in self?.alert("截图未完成", error.localizedDescription, on: display) }
        following.commandDisplay = { [weak self] in self?.interaction.screen.map(displayID) }
        finder.didPlace = { [weak self] window in self?.layout.claim(window) }
        interaction.inputBegan = { [weak self] click in self?.following.newInput(at: click.timestamp) }
        interaction.began = { [weak self] click in self?.following.begin(click) ?? false }
        interaction.completed = { [weak self] click in self?.following.finishClick(at: click.timestamp) }
        interaction.cancelled = { [weak self] click in self?.following.cancelPress(click) }
        interaction.interrupted = { [weak self] in self?.following.cancel() }
        screenshots.preview.willOpen = { [weak self] url, reveal, display in
            if let target = OpenTarget.forURL(url, reveal: reveal) { self?.following.opening(target, on: display) }
        }
        interaction.start()

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(activated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(launched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(terminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let front = NSWorkspace.shared.frontmostApplication, front.activationPolicy == .regular { lastRegularApp = front }
        screensChanged()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        if !prefs.bool(forKey: "hasOpenedMenu") {
            prefs.set(true, forKey: "hasOpenedMenu")
            DispatchQueue.main.async { barItem.button?.performClick(nil) }
        }
    }

    private func refresh() {
        let trusted = AXIsProcessTrusted()
        if !sleeping, let lastTrust, trusted != lastTrust {
            interaction.stop()
            interaction.start()
        }
        lastTrust = trusted
        let windowsOn = trusted && !sleeping && !prefs.bool(forKey: Key.paused)
        following.dock = prefs.bool(forKey: Key.dock)
        following.withinApps = prefs.bool(forKey: Key.within)
        following.fromFinder = prefs.bool(forKey: Key.finder)
        following.setMonitoring(windowsOn && NSScreen.screens.count > 1 && (following.dock || following.withinApps || following.fromFinder))
        if !sleeping { layout.enable(windowsOn && prefs.bool(forKey: Key.restore)) }
        let wanted = desiredMode
        let mode: ShortcutMode = sleeping ? .off : wanted
        if shortcuts.mode != mode {
            do { try shortcuts.select(mode); shortcutIssue = nil }
            catch { shortcutIssue = error.localizedDescription }
        } else { shortcutIssue = nil }
        let windowStatus: String
        if !trusted { windowStatus = "需要辅助功能权限" }
        else if prefs.bool(forKey: Key.paused) { windowStatus = "已暂停" }
        else if NSScreen.screens.count < 2 { windowStatus = "等待第二块屏" }
        else { windowStatus = "已启用" }
        let permission = CGPreflightScreenCaptureAccess() ? "录屏已授权" : "需要录屏权限"
        let binding = shortcuts.mode == .off ? "菜单截图" : shortcuts.mode.title + " 已注册"
        let captureStatus = [binding, permission, shortcutIssue == nil ? nil : "所选快捷键冲突，正在重试"].compactMap { $0 }.joined(separator: " · ")
        let status = "ScreenPair · 窗口跟随" + windowStatus + " · 截图" + captureStatus
        if status != lastStatus {
            lastStatus = status
            item?.button?.toolTip = status
            item?.button?.setAccessibilityHelp(status)
            statusLog.notice("\(status, privacy: .public)")
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuDisplay = (interaction.confirmMenuClick(NSApp.currentEvent) ?? interaction.screen).map(displayID)
    }

    private func menuCommandDisplay() -> CGDirectDisplayID? {
        interaction.confirmMenuClick(NSApp.currentEvent).map(displayID) ?? menuDisplay ?? interaction.screen.map(displayID)
    }

    func applicationWillTerminate(_ notification: Notification) {
        interaction.stop()
        following.setMonitoring(false)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let destination = interaction.screen?.localizedName ?? "等待显示器"
        add("操作屏 · \(destination)", nil, to: menu)
        if !AXIsProcessTrusted() { add("允许移动窗口…", #selector(requestAccessibility), to: menu) }
        add("暂停自动移动和布局恢复", #selector(toggleRule(_:)), to: menu, key: Key.paused, checked: prefs.bool(forKey: Key.paused))
        let rules = submenu("窗口规则", in: menu)
        for (key, title) in [(Key.dock, "程序坞打开或还原窗口时跟随点击"), (Key.within, "应用操作打开的窗口和对话框跟随点击"),
                             (Key.finder, "访达双击文件时跟随到打开它的应用"), (Key.restore, "接回显示器时恢复两块屏的布局")] {
            add(title, #selector(toggleRule(_:)), to: rules, key: key, checked: prefs.bool(forKey: key))
        }
        let excluded = submenu("排除应用", in: rules)
        var apps = exclusions
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { apps[id] = app.localizedName ?? id }
        }
        for (id, name) in apps.sorted(by: { $0.value.localizedStandardCompare($1.value) == .orderedAscending }) {
            add(name, #selector(toggleApp(_:)), to: excluded, key: id, checked: isExcluded(id))
        }
        add("将当前窗口移到操作屏", #selector(summon), to: menu).isEnabled = AXIsProcessTrusted()
        if NSScreen.screens.count > 1 {
            let displays = submenu("将当前窗口送到…", in: menu)
            for screen in NSScreen.screens {
                add(screen.localizedName, #selector(sendToDisplay(_:)), to: displays,
                    key: String(displayID(screen))).isEnabled = AXIsProcessTrusted()
            }
        }
        add("撤销上一次跨屏移动", #selector(undo), to: menu).isEnabled = finder.canUndo
        menu.addItem(.separator())
        add("截取操作屏", #selector(fullShot), to: menu)
        add("在操作屏框选或选窗口…", #selector(areaShot), to: menu)
        let keys = submenu("截图快捷键", in: menu)
        let active = shortcuts.mode == .off ? "当前通过菜单截图" : "当前已注册 " + shortcuts.mode.title
        add(active, nil, to: keys)
        for mode in ShortcutMode.allCases {
            add(mode.title, #selector(setKeys(_:)), to: keys, key: mode.rawValue, checked: desiredMode == mode)
        }
        if shortcutIssue != nil { add("查看快捷键冲突…", #selector(showShortcutIssue), to: menu) }
        if desiredMode != .off && !CGPreflightScreenCaptureAccess() {
            add("允许截屏…", #selector(requestCapture), to: menu)
        }
        menu.addItem(.separator())
        add("登录时打开", #selector(toggleLogin), to: menu, checked: SMAppService.mainApp.status == .enabled)
        add("退出 ScreenPair", #selector(quit), to: menu)
    }

    @discardableResult private func add(_ title: String, _ action: Selector?, to menu: NSMenu,
                                        key: String? = nil, checked: Bool = false) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: "")
        row.target = self
        row.isEnabled = action != nil
        row.representedObject = key
        row.state = checked ? .on : .off
        menu.addItem(row)
        return row
    }

    private func submenu(_ title: String, in menu: NSMenu) -> NSMenu {
        let row = add(title, nil, to: menu)
        row.isEnabled = true
        let child = NSMenu(title: title)
        child.autoenablesItems = false
        row.submenu = child
        return child
    }

    @objc private func toggleRule(_ row: NSMenuItem) {
        guard let key = row.representedObject as? String else { return }
        prefs.set(!prefs.bool(forKey: key), forKey: key)
        following.cancel()
        refresh()
    }

    @objc private func toggleApp(_ row: NSMenuItem) {
        guard let id = row.representedObject as? String else { return }
        var values = exclusions
        if values.removeValue(forKey: id) == nil { values[id] = row.title }
        prefs.set(values, forKey: Key.exclusions)
        following.cancel()
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
            layout.terminated(pid: app.processIdentifier)
            if isExcluded(id) { following.terminated(app.processIdentifier) }
            else { following.watch(app) }
        }
    }

    @objc private func setKeys(_ row: NSMenuItem) {
        guard let value = row.representedObject as? String, let mode = ShortcutMode(rawValue: value) else { return }
        prefs.set(value, forKey: Key.hotkeys)
        refresh()
        if let shortcutIssue { alert("无法启用这组快捷键", shortcutIssue) }
        else if mode != .off && !CGPreflightScreenCaptureAccess() { requestCapture() }
    }

    @objc private func showShortcutIssue() { if let shortcutIssue { alert("截图快捷键未启用", shortcutIssue) } }
    @objc private func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        privacy("Privacy_Accessibility")
    }
    @objc private func requestCapture() {
        if !CGRequestScreenCaptureAccess() { privacy("Privacy_ScreenCapture") }
        refresh()
    }
    private func privacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }

    @objc private func activated(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.activationPolicy == .regular {
            lastRegularApp = app
            following.activated(app)
        }
    }
    @objc private func launched(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { following.launched(app) }
    }
    @objc private func terminated(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            following.terminated(app.processIdentifier)
            layout.terminated(pid: app.processIdentifier)
        }
    }
    @objc private func screensChanged() {
        let screens = NSScreen.screens.map { ScreenGeometry(id: displayID($0), frame: $0.frame, scale: $0.backingScaleFactor) }
                                      .sorted { $0.id < $1.id }
        if screens != desktop {
            desktop = screens
            menuDisplay = nil
            dismissNotice()
            interaction.invalidate(displays: screens.map(\.id))
            screenshots.topologyChanged()
            layout.topologyChanged()
        }
        refresh()
    }
    @objc private func willSleep() {
        sleeping = true
        dismissNotice()
        desktop = []
        interaction.stop()
        interaction.invalidate(displays: [])
        following.setMonitoring(false)
        layout.sleeping = true
        screenshots.cancel()
        refresh()
    }
    @objc private func didWake() {
        sleeping = false
        interaction.start()
        layout.sleeping = false
        screensChanged()
    }
    @objc private func summon() {
        if let id = menuCommandDisplay(), let screen = screenWithID(id) { sendWindow(to: screen) }
    }
    @objc private func sendToDisplay(_ row: NSMenuItem) {
        guard let value = row.representedObject as? String, let id = UInt32(value),
              let screen = NSScreen.screens.first(where: { displayID($0) == id }) else { return }
        sendWindow(to: screen)
    }
    private func sendWindow(to screen: NSScreen) {
        guard let app = lastRegularApp, !app.isTerminated,
              let window = elementAttribute(applicationElement(app.processIdentifier), kAXFocusedWindowAttribute) else { return }
        finder.move(window, to: screen, rescue: true)
    }
    @objc private func undo() { following.cancel(); finder.undo() }
    @objc private func fullShot() { menuShot(.full) }
    @objc private func areaShot() { menuShot(.area) }
    private func menuShot(_ command: ScreenshotCommand) {
        if let id = menuCommandDisplay() { takeShot(command, on: id, at: ProcessInfo.processInfo.systemUptime) }
    }
    private func takeShot(_ command: ScreenshotCommand, on display: CGDirectDisplayID, at time: TimeInterval) {
        guard !sleeping else { return }
        following.newInput(at: time)
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            privacy("Privacy_ScreenCapture")
            return
        }
        screenshots.begin(command, on: display)
    }
    @objc private func toggleLogin() {
        do {
            switch SMAppService.mainApp.status {
            case .enabled: try SMAppService.mainApp.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try SMAppService.mainApp.register()
            }
        } catch { alert("无法更改登录项", error.localizedDescription) }
    }
    @objc private func quit() { NSApplication.shared.terminate(nil) }
    private func alert(_ title: String, _ detail: String, on display: CGDirectDisplayID? = nil) {
        let target = display ?? menuCommandDisplay()
        guard let target, let screen = screenWithID(target) else { return }
        dismissNotice()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let button = alert.addButton(withTitle: "好")
        button.target = self
        button.action = #selector(dismissNotice)
        alert.layout()
        let window = alert.window
        let frame = window.frame
        window.setFrameOrigin(CGPoint(x: screen.visibleFrame.midX - frame.width / 2,
                                      y: screen.visibleFrame.midY - frame.height / 2))
        window.level = .modalPanel
        notice = alert
        window.orderFrontRegardless()
    }
    @objc private func dismissNotice() {
        notice?.window.orderOut(nil)
        notice = nil
    }
}
