import AppKit
import ApplicationServices

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

if CommandLine.arguments.contains("--diagnose") {
    print("ScreenPair \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development")")
    print("Displays: \(NSScreen.screens.count)")
    print("Accessibility: \(AXIsProcessTrusted() ? "granted" : "not granted")")
    print("Screen recording: \(CGPreflightScreenCaptureAccess() ? "granted" : "not granted")")
    exit(0)
}

let controller = MainActor.assumeIsolated { AppController() }
app.delegate = controller
app.run()
