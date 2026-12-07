import AppKit

private let levelRequest = Notification.Name("io.github.foolyuyu.ScreenPairBrightness.setLevel")
private let bundleID = "io.github.foolyuyu.ScreenPairBrightness"

@MainActor final class BrightnessApp: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let heading = NSMenuItem()
    private let detail = NSMenuItem()
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let pause = NSMenuItem(title: "暂停映射", action: #selector(toggle), keyEquivalent: "")
    private var mapping: MappingController?
    private var sleeping = false
    private var screensAsleep = false
    private var sessionInactive = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(systemSymbolName: "sun.min", accessibilityDescription: "外接屏亮度")
        item.button?.title = " –"
        item.button?.toolTip = "外接屏亮度"
        let menu = NSMenu()
        menu.autoenablesItems = false
        heading.title = "外接屏亮度"
        heading.isEnabled = false
        detail.title = "正在读取显示器"
        detail.isEnabled = false
        menu.addItem(heading)

        let row = NSMenuItem()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 212, height: 30))
        slider.frame = NSRect(x: 16, y: 3, width: 180, height: 24)
        slider.target = self
        slider.action = #selector(slide(_:))
        slider.isContinuous = false
        slider.isEnabled = false
        slider.setAccessibilityLabel("外接屏亮度，0 到 100")
        container.addSubview(slider)
        row.view = container
        menu.addItem(row)
        menu.addItem(detail)
        menu.addItem(.separator())
        pause.target = self
        pause.isEnabled = false
        menu.addItem(pause)
        menu.addItem(withTitle: "退出外接屏亮度", action: #selector(quit), keyEquivalent: "").target = self
        item.menu = menu
        do {
            let config = try Calibration.load()
            heading.title = config.displayName
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/m1ddc")
            mapping = try MappingController(config: config, helper: helper) { [weak self] value in
                MainActor.assumeIsolated { self?.display(value) }
            }
            pause.isEnabled = true
        } catch {
            detail.title = error.localizedDescription
            item.button?.toolTip = detail.title
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(requested(_:)), name: levelRequest, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(self, selector: #selector(environment(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(environment(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func display(_ value: BrightnessStatus) {
        item.button?.title = value.available ? " \(value.level)" : " –"
        item.button?.toolTip = "\(heading.title) · \(value.level) · \(value.detail)"
        if slider.cell?.isHighlighted != true { slider.integerValue = value.level }
        slider.isEnabled = value.available
        detail.title = value.detail
        pause.state = value.paused ? .on : .off
    }

    @objc private func environment(_ note: Notification) {
        switch note.name {
        case NSWorkspace.willSleepNotification: sleeping = true
        case NSWorkspace.didWakeNotification: sleeping = false
        case NSWorkspace.screensDidSleepNotification: screensAsleep = true
        case NSWorkspace.screensDidWakeNotification: screensAsleep = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        default: break
        }
        mapping?.desktopChanged(suspended: sleeping || screensAsleep || sessionInactive)
    }

    @objc private func slide(_ sender: NSSlider) { mapping?.setLevel(Int(sender.doubleValue.rounded())) }
    @objc private func requested(_ note: Notification) {
        guard let text = note.object as? String, let v = Int(text), (0...100).contains(v) else { return }
        mapping?.setLevel(v)
    }
    @objc private func toggle() { mapping?.togglePause() }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { mapping?.stop() }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if !arguments.isEmpty {
    guard arguments.count == 2, arguments[0] == "--set", let number = Int(arguments[1]), (0...100).contains(number) else {
        fputs("Usage: ScreenPairBrightness --set 0…100\n", stderr)
        exit(2)
    }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) else {
        fputs("请先打开 ScreenPairBrightness.app\n", stderr)
        exit(1)
    }
    DistributedNotificationCenter.default().postNotificationName(levelRequest, object: String(number), userInfo: nil, deliverImmediately: true)
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { BrightnessApp() }
app.delegate = delegate
app.run()
