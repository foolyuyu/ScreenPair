import AppKit
import ApplicationServices

let args = CommandLine.arguments
if args.count == 4, args[1] == "--finish-update", let pid = pid_t(args[2]) {
    do {
        try PreparedUpdate.finishRelaunch(parent: pid, installed: URL(fileURLWithPath: args[3], isDirectory: true),
                                          backup: Bundle.main.bundleURL)
        exit(0)
    } catch {
        NSLog("ScreenPair 更新未完成 %@", error.localizedDescription)
        exit(1)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

if CommandLine.arguments.contains("--diagnose") {
    print("ScreenPair \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development")")
    print("Displays: \(NSScreen.screens.count)")
    print("Desktop: \(DisplayTopology.read().isExtended ? "extended" : "system defaults")")
    print("Accessibility: \(AXIsProcessTrusted() ? "granted" : "not granted")")
    print("Screen recording preflight: \(CGPreflightScreenCaptureAccess() ? "granted" : "not granted")")
    exit(0)
}

let controller = MainActor.assumeIsolated { AppController() }
app.delegate = controller
app.run()
