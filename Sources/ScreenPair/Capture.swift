import AppKit
import ScreenCaptureKit
import ScreenPairCore
import ImageIO
import UniformTypeIdentifiers

/// A successful ScreenCaptureKit read is stronger evidence than a cached Core Graphics
/// preflight. Discard that evidence when the OS reports a permission change.
struct CaptureAccess {
    private var preflight: Bool?
    private(set) var verified: Bool?
    var available: Bool { verified ?? preflight ?? false }

    mutating func observe(preflight value: Bool) {
        if preflight != value { preflight = value; verified = nil }
    }

    mutating func recordCapture(_ allowed: Bool, preflight: Bool) {
        observe(preflight: preflight)
        verified = allowed
    }

    func shortcutMode(_ preference: ShortcutMode, on desktop: DisplayTopology) -> ShortcutMode {
        available && desktop.isExtended ? preference : .off
    }

    static func isDenial(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
    }

    var status: String {
        if let verified { return verified ? "截屏已实测可用" : "macOS 拒绝了截屏" }
        return available ? "录屏已授权" : "等待录屏授权"
    }
}

enum ShotError: LocalizedError {
    case missingScreen, missingWindow, badImage
    var errorDescription: String? {
        switch self {
        case .missingScreen: return "起始显示器已断开。"
        case .missingWindow: return "选中的窗口已经关闭。"
        case .badImage: return "无法保存 PNG 截图。"
        }
    }
}

struct Target {
    let id: CGDirectDisplayID
    let area: CGRect? // Display-local points from the upper left.
    let window: CGWindowID?
}

@MainActor func capture(_ target: Target) async throws -> CGImage {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let display = content.displays.first(where: { $0.displayID == target.id }) else { throw ShotError.missingScreen }
    let filter: SCContentFilter
    if let windowID = target.window {
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else { throw ShotError.missingWindow }
        filter = SCContentFilter(display: display, including: [window])
    } else {
        filter = SCContentFilter(display: display, excludingWindows: content.windows.filter {
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        })
    }
    let bounds = CGRect(origin: .zero, size: CGDisplayBounds(target.id).size)
    let area = (target.area ?? bounds).intersection(bounds)
    guard !area.isEmpty else { throw ShotError.missingScreen }
    let config = SCStreamConfiguration()
    config.sourceRect = area
    config.width = max(1, Int((area.width * CGFloat(filter.pointPixelScale)).rounded()))
    config.height = max(1, Int((area.height * CGFloat(filter.pointPixelScale)).rounded()))
    config.showsCursor = false
    config.captureResolution = .best
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
}

func save(_ image: CGImage, to destination: URL? = nil, at date: Date = Date()) throws -> URL {
    let prefs = UserDefaults(suiteName: "com.apple.screencapture")
    let path = prefs?.string(forKey: "location")
    let folder = destination ?? path.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
    let base = "截屏 " + formatter.string(from: date)
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw ShotError.badImage }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw ShotError.badImage }
    for n in 1...999 {
        let url = folder.appendingPathComponent((n == 1 ? base : base + " (" + String(n) + ")") + ".png")
        do { try (data as Data).write(to: url, options: .withoutOverwriting); return url }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError { continue }
    }
    throw ShotError.badImage
}

final class PreviewView: NSImageView, NSDraggingSource {
    var url: URL?
    var dismiss: (() -> Void)?
    var willOpen: ((URL, Bool) -> Void)?
    var dragged = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for (title, action) in [("拷贝图像", #selector(copyFileImage)), ("在访达中显示", #selector(revealFile)), ("关闭预览", #selector(closePreview))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }
    @objc private func copyFileImage() {
        guard let url, let image = NSImage(contentsOf: url) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        dismiss?()
    }
    @objc private func revealFile() {
        guard let url else { return }
        willOpen?(url, true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        dismiss?()
    }
    @objc private func closePreview() { dismiss?() }
    override func mouseDown(with event: NSEvent) { dragged = false }
    override func mouseUp(with event: NSEvent) {
        guard !dragged, let url else { return }
        willOpen?(url, false)
        NSWorkspace.shared.open(url)
        dismiss?()
    }
    override func mouseDragged(with event: NSEvent) {
        guard !dragged, let url else { return }
        dragged = true
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { dismiss?() }
}

@MainActor final class Preview {
    var willOpen: ((URL, Bool, CGDirectDisplayID) -> Void)?
    var panel: NSPanel?
    var timeout: Timer?
    func close() { timeout?.invalidate(); panel?.orderOut(nil); panel = nil }
    func show(_ image: CGImage, file: URL, screen: NSScreen, present: (NSPanel) -> Void) {
        close()
        let frame = previewFrame(in: screen.visibleFrame, image: CGSize(width: image.width, height: image.height))
        let local = frame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        let panel = NSPanel(contentRect: local, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true, screen: screen)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let container = NSView(frame: CGRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        container.layer?.cornerRadius = 7
        let view = PreviewView(frame: container.bounds.insetBy(dx: 4, dy: 4))
        let scale = min(view.bounds.width / CGFloat(image.width), view.bounds.height / CGFloat(image.height))
        view.image = NSImage(cgImage: image, size: CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale))
        view.imageScaling = .scaleProportionallyUpOrDown
        view.url = file
        let previewDisplay = displayID(screen)
        view.willOpen = { [weak self] url, reveal in self?.willOpen?(url, reveal, previewDisplay) }
        view.dismiss = { [weak self] in self?.close() }
        container.addSubview(view)
        panel.contentView = container
        panel.setFrame(frame, display: false)
        self.panel = panel
        present(panel)
        timeout = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self, weak view] _ in
            MainActor.assumeIsolated { if view?.dragged != true { self?.close() } }
        }
    }
}
