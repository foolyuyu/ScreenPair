import AppKit
import ApplicationServices
import ServiceManagement

@MainActor final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let prefs = UserDefaults.standard
    private let finder = WindowMover()
    private lazy var following = WindowFollowing(mover: finder, excluded: isExcluded)
    private lazy var layout = LayoutRestore(excluded: isExcluded)
    private let screenshots = Screenshots()
    private let shortcuts = ScreenshotShortcuts()
    private let menu = NSMenu()
    private var item: NSStatusItem?
    private var lastRegularApp: NSRunningApplication?
    private var shortcutIssue: String?
    private var lastRequestedMode: ShortcutMode?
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
        prefs.register(defaults: [Key.dock: true, Key.within: true, Key.finder: true, Key.restore: true])
        let barItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        barItem.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "ScreenPair 双屏设置")
        barItem.button?.toolTip = "ScreenPair · 双屏设置"
        menu.delegate = self
        menu.autoenablesItems = false
        barItem.menu = menu
        item = barItem
        shortcuts.action = { [weak self] id in self?.takeShot(area: id == 4) }
        screenshots.errorHandler = { [weak self] error in self?.alert("截图未完成", error.localizedDescription) }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(activated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(terminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let front = NSWorkspace.shared.frontmostApplication, front.activationPolicy == .regular { lastRegularApp = front }
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        if !prefs.bool(forKey: "hasOpenedMenu") {
            prefs.set(true, forKey: "hasOpenedMenu")
            DispatchQueue.main.async { barItem.button?.performClick(nil) }
        }
    }

    private func refresh() {
        let windowsOn = AXIsProcessTrusted() && !sleeping && !prefs.bool(forKey: Key.paused)
        following.dock = prefs.bool(forKey: Key.dock)
        following.withinApps = prefs.bool(forKey: Key.within)
        following.fromFinder = prefs.bool(forKey: Key.finder)
        following.setMonitoring(windowsOn && NSScreen.screens.count > 1 && (following.dock || following.withinApps || following.fromFinder))
        if !sleeping { layout.enable(windowsOn && prefs.bool(forKey: Key.restore)) }
        let wanted = desiredMode
        let mode = wanted != .off && CGPreflightScreenCaptureAccess() ? wanted : .off
        if mode != lastRequestedMode {
            do { try shortcuts.select(mode); shortcutIssue = nil }
            catch { shortcutIssue = error.localizedDescription }
            lastRequestedMode = mode
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add("ScreenPair · \(NSScreen.screens.count) 块屏幕", nil, to: menu)
        if !AXIsProcessTrusted() { add("允许移动窗口…", #selector(requestAccessibility), to: menu) }
        add("暂停自动移动和布局恢复", #selector(toggleRule(_:)), to: menu, key: Key.paused, checked: prefs.bool(forKey: Key.paused))
        let rules = submenu("窗口规则", in: menu)
        for (key, title) in [(Key.dock, "从程序坞召回当前窗口"), (Key.within, "应用内打开的窗口跟随点击"),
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
        add("将当前窗口移到指针所在屏", #selector(summon), to: menu).isEnabled = AXIsProcessTrusted()
        if NSScreen.screens.count > 1 {
            let displays = submenu("将当前窗口送到…", in: menu)
            for screen in NSScreen.screens {
                add(screen.localizedName, #selector(sendToDisplay(_:)), to: displays,
                    key: String(displayID(screen))).isEnabled = AXIsProcessTrusted()
            }
        }
        add("撤销上一次跨屏移动", #selector(undo), to: menu).isEnabled = finder.canUndo
        menu.addItem(.separator())
        add("截取指针所在屏", #selector(fullShot), to: menu)
        add("在当前屏框选或选窗口…", #selector(areaShot), to: menu)
        let keys = submenu("截图快捷键", in: menu)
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
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) { layout.terminated(pid: app.processIdentifier) }
    }

    @objc private func setKeys(_ row: NSMenuItem) {
        guard let value = row.representedObject as? String, let mode = ShortcutMode(rawValue: value) else { return }
        if mode != .off && !CGPreflightScreenCaptureAccess() {
            prefs.set(value, forKey: Key.hotkeys)
            requestCapture()
            return
        }
        do {
            try shortcuts.select(mode)
            prefs.set(value, forKey: Key.hotkeys)
            lastRequestedMode = mode
            shortcutIssue = nil
        } catch {
            alert("无法启用这组快捷键", error.localizedDescription)
        }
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
           app.activationPolicy == .regular { lastRegularApp = app }
    }
    @objc private func terminated(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { layout.terminated(pid: app.processIdentifier) }
    }
    @objc private func screensChanged() {
        following.cancel()
        screenshots.topologyChanged()
        layout.topologyChanged()
        refresh()
    }
    @objc private func willSleep() {
        sleeping = true
        following.setMonitoring(false)
        layout.sleeping = true
        screenshots.cancel()
    }
    @objc private func didWake() {
        sleeping = false
        layout.sleeping = false
        screensChanged()
    }
    @objc private func summon() {
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) {
            sendWindow(to: screen)
        }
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
    @objc private func fullShot() { takeShot(area: false) }
    @objc private func areaShot() { takeShot(area: true) }
    private func takeShot(area: Bool) {
        guard CGPreflightScreenCaptureAccess() else { requestCapture(); return }
        following.cancel()
        screenshots.begin(area: area)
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
    private func alert(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
