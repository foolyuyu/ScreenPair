import AppKit

// A separate process gives the test ordinary AX windows to move without touching anyone's apps.
let app = NSApplication.shared
app.setActivationPolicy(ProcessInfo.processInfo.environment["SCREENPAIR_DOCK_TILE"] == "1" ? .regular : .accessory)
final class FixtureActions: NSObject {
    let target: NSScreen
    var panels: [NSPanel] = []
    init(target: NSScreen) { self.target = target }
    @objc func mark(_ sender: NSButton) { sender.title = "Item marked" }
    @objc func dialog() {
        let area = NSScreen.screens[0].visibleFrame
        let frame = CGRect(x: area.midX - 110, y: area.midY - 55, width: 220, height: 110)
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "ScreenPair test dialog \(panels.count + 1)"
        panel.setAccessibilitySubrole(.systemDialog)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.hidesOnDeactivate = false
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        panels.append(panel)
    }
    @objc func performNewWindowShortcut() {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                           characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45) else { return }
        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
    }
    @objc func panel() {
        let area = target.visibleFrame
        let rect = CGRect(x: area.midX - 60, y: area.midY - 30, width: 120, height: 60)
        let panel = NSPanel(contentRect: rect, styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "ScreenPair fixture panel"
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.hidesOnDeactivate = false
        panel.setFrameOrigin(rect.origin)
        panel.orderBack(nil)
        panels.append(panel)
    }
}
let actions = FixtureActions(target: NSScreen.screens.last!)
let menu = NSMenu()
let root = menu.addItem(withTitle: "Fixture", action: nil, keyEquivalent: "")
let commands = NSMenu(title: "Fixture")
commands.addItem(withTitle: "Show test panel", action: #selector(FixtureActions.panel), keyEquivalent: "n").target = actions
root.submenu = commands
app.mainMenu = menu
var windows: [NSWindow] = []
var metadata: [[String: UInt32]] = []
let screens = NSScreen.screens
let sameScreen = ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE_SAME_SCREEN"] == "1"
let destinations = sameScreen || screens.count == 1 ? [screens[0], screens[0]] : screens
let colors: [NSColor] = [.systemRed, .systemGreen, .systemBlue]
for (index, screen) in destinations.enumerated() {
    let frame = screen.visibleFrame
    let rect = CGRect(x: frame.midX - 100 + CGFloat(index * 25), y: frame.midY - 70, width: 200, height: 140)
    let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    let fullscreenTestWindow = index == 0 && ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE_FULLSCREEN_WINDOW"] == "1"
    var window = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    if fullscreenTestWindow { window.collectionBehavior = [.fullScreenPrimary] }
    window.setFrameOrigin(rect.origin)
    window.ignoresMouseEvents = true
    window.orderBack(nil)
    if !fullscreenTestWindow, !window.isOnActiveSpace {
        // An ordinary window cannot join another application's native fullscreen Space.
        // Use a real nonactivating panel there so the fixture need not take over that desktop.
        window.close()
        let panel = NSPanel(contentRect: rect, styleMask: style.union(.nonactivatingPanel), backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.ignoresMouseEvents = true
        panel.setFrameOrigin(rect.origin)
        panel.orderFrontRegardless()
        window = panel
    }
    window.title = "ScreenPair test \(index)"
    window.backgroundColor = colors[index % colors.count]
    if index == 0 {
        let button = NSButton(title: "Show test panel", target: actions, action: #selector(FixtureActions.panel))
        button.frame = CGRect(x: 8, y: 4, width: 120, height: 24)
        window.contentView?.addSubview(button)
        let link = NSButton(title: "Play fixture video", target: actions, action: #selector(FixtureActions.panel))
        link.frame = CGRect(x: 8, y: 36, width: 140, height: 24)
        link.setAccessibilityRole(.link)
        link.setAccessibilityURL(URL(string: "https://example.invalid/screenpair-video"))
        window.contentView?.addSubview(link)
        let mark = NSButton(title: "Mark item", target: actions, action: #selector(FixtureActions.mark(_:)))
        mark.frame = CGRect(x: 8, y: 68, width: 105, height: 24)
        window.contentView?.addSubview(mark)
        let shortcut = NSButton(title: "Run test shortcut", target: actions, action: #selector(FixtureActions.performNewWindowShortcut))
        shortcut.frame = CGRect(x: 8, y: 98, width: 130, height: 24)
        window.contentView?.addSubview(shortcut)
    }
    if index == 1 {
        let button = NSButton(title: "Open helper dialog", target: actions, action: #selector(FixtureActions.dialog))
        button.frame = CGRect(x: 8, y: 8, width: 150, height: 24)
        window.contentView?.addSubview(button)
    }
    windows.append(window)
    let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
    metadata.append(["display": id, "window": UInt32(window.windowNumber)])
}
DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
    let data = try! JSONSerialization.data(withJSONObject: metadata)
    try! data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
}
Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { _ in app.terminate(nil) }
app.run()
