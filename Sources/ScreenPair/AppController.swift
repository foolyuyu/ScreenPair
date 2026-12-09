import AppKit
import ApplicationServices
import OSLog
import ServiceManagement

@MainActor final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let prefs = UserDefaults.standard
    private let finder = WindowMover()
    private lazy var following = WindowFollowing(mover: finder, excluded: isExcluded, interaction: interaction)
    private lazy var layout = LayoutRestore(excluded: isExcluded)
    private let interaction = InteractionDisplay()
    private lazy var banners = NotificationBanners { [weak self] in
        self?.interaction.screen.map(displayID)
    }
    private let screenshots = Screenshots()
    private let shortcuts = ScreenshotShortcuts()
    private let menu = NSMenu()
    private var item: NSStatusItem?
    private var notice: NSAlert?
    private var lastRegularApp: NSRunningApplication?
    private var access = CaptureAccess()
    private var verifyingCapture = false
    private var shortcutIssue: String?
    private var desktop = DisplayTopology([])
    private var lastTrust: Bool?
    private var lastStatus: String?
    private let statusLog = Logger(subsystem: "io.github.foolyuyu.ScreenPair", category: "status")
    private var sleeping = false
    private var refreshTimer: Timer?

    private enum Key {
        static let paused = "windowRulesPaused"
        static let dock = "followDock"
        static let within = "followAppWindows"
        static let appSwitch = "followApplicationSwitcher"
        static let finder = "followFinderDocuments"
        static let restore = "restoreLayouts"
        static let banners = "followNotificationBanners"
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
        prefs.register(defaults: [Key.dock: true, Key.within: true, Key.finder: true, Key.restore: true, Key.banners: true, Key.appSwitch: true])
        let barItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        barItem.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "ScreenPair 双屏设置")
        barItem.button?.toolTip = "ScreenPair · 双屏设置"
        menu.delegate = self
        menu.autoenablesItems = false
        barItem.menu = menu
        item = barItem
        shortcuts.bind(to: interaction, available: { [weak self] in
            guard let self, !self.sleeping else { return false }
            self.access.observe(preflight: CGPreflightScreenCaptureAccess())
            return self.access.available && DisplayTopology.read().isExtended
        }) { [weak self] command, display, time in
            guard DisplayTopology.read().isExtended else { return }
            self?.takeShot(command, on: display, at: time)
        }
        screenshots.didReadDisplay = { [weak self] in self?.recordAccess(true) }
        screenshots.errorHandler = { [weak self] error, display in self?.captureFailed(error, on: display) }
        finder.didPlace = { [weak self] window in self?.layout.claim(window) }
        following.pendingLayout = { [weak self] window in self?.layout.isPending(window) == true }
        interaction.inputBegan = { [weak self] click in self?.following.newInput(at: click.timestamp) }
        interaction.began = { [weak self] click in self?.following.begin(click) ?? false }
        interaction.completed = { [weak self] click in self?.following.finishClick(at: click.timestamp) }
        interaction.cancelled = { [weak self] click in self?.following.cancelPress(click) }
        interaction.interrupted = { [weak self] in self?.following.cancel() }
        interaction.keyboardCommand = { [weak self] pid, display, time in self?.following.command(in: pid, on: display, at: time) }
        interaction.frontmostPID = { [weak self] in self?.lastRegularApp?.processIdentifier }
        interaction.switchedApplication = { [weak self] origin, time, display in self?.following.switchedApplication(from: origin, at: time, on: display) }
        screenshots.preview.willOpen = { [weak self] url, reveal, display in
            if let target = OpenTarget.forURL(url, reveal: reveal) { self?.following.opening(target, on: display) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(activated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(launched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(terminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensChanged), name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensChanged), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensChanged), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensChanged), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let front = NSWorkspace.shared.frontmostApplication, front.activationPolicy == .regular { lastRegularApp = front }
        screensChanged()
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        if CommandLine.arguments.contains("--verify-capture"), let screen = interaction.screen {
            verifyCapture(on: displayID(screen), showResult: false)
        } else if !prefs.bool(forKey: "hasOpenedMenu") {
            prefs.set(true, forKey: "hasOpenedMenu")
            DispatchQueue.main.async { barItem.button?.performClick(nil) }
        }
    }

    private func refresh() {
        let updated = sleeping ? DisplayTopology([]) : DisplayTopology.read()
        let trusted = AXIsProcessTrusted()
        if updated != desktop {
            let wasExtended = desktop.isExtended
            desktop = updated
            dismissNotice()
            if wasExtended && !desktop.isExtended { interaction.stop() }
            interaction.topologyChanged()
            if desktop.isExtended { screenshots.topologyChanged() }
            else { screenshots.cancel() }
            layout.topologyChanged()
        }
        let windowsOn = trusted && !sleeping && !prefs.bool(forKey: Key.paused)
        following.followAppSwitch = prefs.bool(forKey: Key.appSwitch)
        if desktop.isExtended {
            if let lastTrust, lastTrust != trusted { interaction.stop() }
            interaction.start(watchingSwitcher: windowsOn && following.followAppSwitch, watchingCommands: windowsOn && prefs.bool(forKey: Key.within))
        }
        lastTrust = trusted
        banners.update(enabled: trusted && !sleeping && prefs.bool(forKey: Key.banners), topology: desktop)
        following.dock = prefs.bool(forKey: Key.dock)
        following.withinApps = prefs.bool(forKey: Key.within)
        following.fromFinder = prefs.bool(forKey: Key.finder)
        following.setMonitoring(windowsOn && desktop.isExtended && (following.dock || following.withinApps || following.fromFinder || following.followAppSwitch))
        if !sleeping { layout.enable(windowsOn && prefs.bool(forKey: Key.restore)) }
        let wanted = desiredMode
        access.observe(preflight: CGPreflightScreenCaptureAccess())
        let mode = access.shortcutMode(wanted, on: desktop)
        do { try shortcuts.select(mode); shortcutIssue = nil }
        catch { shortcutIssue = error.localizedDescription }
        let windowStatus: String
        if !desktop.isExtended { windowStatus = "系统默认" }
        else if !trusted { windowStatus = "需要辅助功能权限" }
        else if prefs.bool(forKey: Key.paused) { windowStatus = "已暂停" }
        else { windowStatus = "已启用" }
        let binding = shortcuts.mode == .off ? "快捷键已释放" : shortcuts.mode.title + " 已启用"
        let captureStatus = [binding, access.status, shortcutIssue].compactMap { $0 }.joined(separator: " · ")
        let bannerStatus: String
        if !desktop.isExtended { bannerStatus = "系统默认" }
        else if !prefs.bool(forKey: Key.banners) { bannerStatus = "已关闭" }
        else if !trusted { bannerStatus = "需要辅助功能权限" }
        else { bannerStatus = banners.isMonitoring ? "已启用" : "等待可用桌面" }
        let status = "ScreenPair · 窗口跟随" + windowStatus + " · 通知" + bannerStatus + " · 截图" + captureStatus
        if status != lastStatus {
            lastStatus = status
            item?.button?.toolTip = status
            item?.button?.setAccessibilityHelp(status)
            statusLog.notice("\(status, privacy: .public)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        banners.stop()
        interaction.stop()
        following.setMonitoring(false)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let destination = interaction.screen?.localizedName ?? "等待显示器"
        add(desktop.isExtended ? "扩展桌面 · 指针所在屏 \(destination)" : "单屏或镜像 · 使用系统默认操作", nil, to: menu)
        if !AXIsProcessTrusted() { add("允许移动窗口…", #selector(requestAccessibility), to: menu) }
        add("暂停窗口跟随和布局恢复", #selector(toggleRule(_:)), to: menu, key: Key.paused, checked: prefs.bool(forKey: Key.paused))
        let rules = submenu("窗口规则", in: menu)
        for (key, title) in [(Key.dock, "程序坞打开或还原窗口时跟随指针"), (Key.within, "新窗口和对话框出现在指针所在屏"),
                             (Key.appSwitch, "⌘Tab 切换时将选中的窗口移到指针屏"),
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
        if desktop.isExtended {
            let displays = submenu("将当前窗口送到…", in: menu)
            for screen in DisplayTopology.screens {
                add(screen.localizedName, #selector(sendToDisplay(_:)), to: displays,
                    key: String(displayID(screen))).isEnabled = AXIsProcessTrusted()
            }
        }
        add("撤销上一次跨屏移动", #selector(undo), to: menu).isEnabled = finder.canUndo
        menu.addItem(.separator())
        add("新通知显示在操作屏", #selector(toggleRule(_:)), to: menu, key: Key.banners, checked: prefs.bool(forKey: Key.banners))
        add("截取操作屏", #selector(fullShot), to: menu)
        add("在操作屏框选或选窗口…", #selector(areaShot), to: menu)
        let keys = submenu("截图快捷键", in: menu)
        let active = shortcuts.mode == .off ? "快捷键已释放 · " + access.status : "当前已启用 " + shortcuts.mode.title
        add(active, nil, to: keys)
        for mode in ShortcutMode.allCases {
            add(mode.title, #selector(setKeys(_:)), to: keys, key: mode.rawValue, checked: desiredMode == mode)
        }
        if shortcutIssue != nil { add("查看快捷键状态…", #selector(showShortcutIssue), to: keys) }
        add(verifyingCapture ? "正在验证截屏权限…" : "验证截屏权限", #selector(checkCapture), to: keys).isEnabled = !verifyingCapture
        if !access.available {
            add("打开录屏权限设置…", #selector(openCaptureSettings), to: menu)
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
        if key != Key.banners { following.cancel() }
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
        guard let value = row.representedObject as? String, ShortcutMode(rawValue: value) != nil else { return }
        prefs.set(value, forKey: Key.hotkeys)
        refresh()
        if let shortcutIssue { alert("无法启用这组快捷键", shortcutIssue) }
    }

    @objc private func showShortcutIssue() { if let shortcutIssue { alert("截图快捷键未启用", shortcutIssue) } }
    @objc private func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        privacy("Privacy_Accessibility")
    }
    @objc private func openCaptureSettings() { privacy("Privacy_ScreenCapture") }

    @objc private func checkCapture() {
        if let display = interaction.screen.map(displayID) { verifyCapture(on: display, showResult: true) }
    }

    private func verifyCapture(on display: CGDirectDisplayID, showResult: Bool) {
        guard !verifyingCapture, !sleeping else { return }
        verifyingCapture = true
        Task { @MainActor in
            defer { verifyingCapture = false }
            do {
                // Use the same protected API and identity as a real screenshot. Discard the
                // one-point crop in memory without writing a file or touching the clipboard.
                _ = try await capture(Target(id: display, area: CGRect(x: 0, y: 0, width: 1, height: 1), window: nil))
                recordAccess(true)
                statusLog.notice("ScreenCaptureKit 验证成功")
                if showResult { alert("截屏权限可用", "当前安装的 ScreenPair 已成功读取操作屏。", on: display) }
            } catch {
                let reason = error as NSError
                statusLog.notice("ScreenCaptureKit 验证失败 \(reason.domain, privacy: .public) \(reason.code)")
                captureFailed(error, on: display, showResult: showResult)
            }
        }
    }

    private func recordAccess(_ allowed: Bool) {
        access.recordCapture(allowed, preflight: CGPreflightScreenCaptureAccess())
        refresh()
    }

    private func captureFailed(_ error: Error, on display: CGDirectDisplayID, showResult: Bool = true) {
        if CaptureAccess.isDenial(error) {
            recordAccess(false)
            if showResult {
                alert("macOS 拒绝了这次截屏", "截图快捷键已释放。请在录屏权限中启用当前安装的 ScreenPair，并按系统提示重新打开。如果开关已打开却仍被拒绝，可移除旧条目，再添加当前应用。", on: display)
            }
        } else if showResult { alert("截图未完成", error.localizedDescription, on: display) }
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
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            if app.bundleIdentifier == NotificationBannerAX.bundleID { refresh() }
            following.launched(app)
        }
    }
    @objc private func terminated(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            following.terminated(app.processIdentifier)
            layout.terminated(pid: app.processIdentifier)
        }
    }
    @objc private func screensChanged() { refresh() }
    @objc private func willSleep() {
        sleeping = true
        dismissNotice()
        following.setMonitoring(false)
        layout.sleeping = true
        screenshots.cancel()
        refresh()
    }
    @objc private func didWake() {
        sleeping = false
        layout.sleeping = false
        screensChanged()
    }
    @objc private func summon() {
        if let screen = interaction.screen { sendWindow(to: screen) }
    }
    @objc private func sendToDisplay(_ row: NSMenuItem) {
        guard let value = row.representedObject as? String, let id = UInt32(value),
              let screen = screenWithID(id) else { return }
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
        if let id = interaction.screen.map(displayID) { takeShot(command, on: id, at: ProcessInfo.processInfo.systemUptime) }
    }
    private func takeShot(_ command: ScreenshotCommand, on display: CGDirectDisplayID, at time: TimeInterval) {
        guard !sleeping else { return }
        following.newInput(at: time)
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
        let target = display ?? interaction.screen.map(displayID)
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
