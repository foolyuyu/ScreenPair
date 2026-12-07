import AppKit

// A separate process gives the test ordinary AX windows to move without touching anyone's apps.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var windows: [NSWindow] = []
var metadata: [[String: UInt32]] = []
for (index, screen) in NSScreen.screens.prefix(2).enumerated() {
    let frame = screen.visibleFrame
    let rect = CGRect(x: frame.midX - 100, y: frame.midY - 70, width: 200, height: 140)
    let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "ScreenPair test \(index)"
    window.backgroundColor = index == 0 ? .systemRed : .systemGreen
    window.ignoresMouseEvents = true
    window.orderBack(nil)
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
