import AppKit
import Carbon
import OSLog

/// The system screenshot keys that can present a floating thumbnail. Control
/// variants copy to the clipboard and never show one.
enum ScreenshotChord: Equatable {
    case screen, selection, toolbar

    init?(keyCode: Int, flags: CGEventFlags) {
        let modifiers = flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        guard modifiers == [.maskCommand, .maskShift] else { return nil }
        switch keyCode {
        case kVK_ANSI_3: self = .screen
        case kVK_ANSI_4: self = .selection
        case kVK_ANSI_5: self = .toolbar
        default: return nil
        }
    }

    /// A full-screen shot presents at once. A selection or the toolbar waits for the user.
    var watchDuration: TimeInterval { self == .screen ? 5 : 60 }
}

/// macOS draws the thumbnail inside a transparent host window as large as a display,
/// in that host's bottom-right corner. Writing the thumbnail's AX position moves the
/// host so that its left edge lands on x and the thumbnail's bottom on y + height.
enum ThumbnailPlacement {
    static func position(on display: CGRect, host: CGSize, thumbnailHeight: CGFloat) -> CGPoint {
        CGPoint(x: display.maxX - host.width, y: display.maxY - thumbnailHeight)
    }

    static func isPlaced(host: CGRect, on display: CGRect) -> Bool {
        abs(host.maxX - display.maxX) <= 2 && abs(host.maxY - display.maxY) <= 2
    }
}

/// Moves the native screenshot thumbnail to the display under the pointer. It only
/// listens to keys, never reads pixels, and writes one position per presentation:
/// repeated writes interrupt the system's slide-in animation.
final class ScreenshotThumbnail {
    static let bundleID = "com.apple.screencaptureui"
    private var tap: CFMachPort?
    private var timer: Timer?
    private var deadline: TimeInterval = 0
    private var lastSize: CGSize?
    private let log = Logger(subsystem: "io.github.foolyuyu.ScreenPair", category: "screenshot-thumbnail")

    var isEnabled: Bool { tap != nil }

    func enable(_ enabled: Bool) {
        guard enabled else {
            if let tap { CFMachPortInvalidate(tap) }
            tap = nil
            finish()
            return
        }
        if let tap {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                eventsOfInterest: mask, callback: { _, type, event, info in
            let pass = Unmanaged.passUnretained(event)
            guard let info else { return pass }
            let owner = Unmanaged<ScreenshotThumbnail>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return pass
            }
            guard type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return pass }
            let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if let chord = ScreenshotChord(keyCode: key, flags: event.flags) {
                owner.watch(for: chord.watchDuration)
            } else if key == kVK_Escape, owner.timer != nil, owner.lastSize == nil {
                owner.finish()
            }
            return pass
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let tap {
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func watch(for duration: TimeInterval) {
        deadline = ProcessInfo.processInfo.systemUptime + duration
        lastSize = nil
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        lastSize = nil
    }

    private func poll() {
        guard ProcessInfo.processInfo.systemUptime < deadline else { finish(); return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first,
              let (thumbnail, frame) = thumbnail(in: app.processIdentifier) else { lastSize = nil; return }
        // Wait until the slide-in has settled on its final size, then write once.
        guard lastSize == frame.size else { lastSize = frame.size; return }
        finish()
        place(thumbnail, frame: frame, pid: app.processIdentifier)
    }

    private func thumbnail(in pid: pid_t) -> (AXUIElement, CGRect)? {
        let windows = attribute(applicationElement(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
        for window in windows where attribute(window, kAXSubroleAttribute) as? String == "AXSystemDialog" {
            if let frame = windowFrame(window), frame.width > 0, frame.height > 0, frame.width < 400, frame.height < 400 {
                return (window, frame)
            }
        }
        return nil
    }

    private func host(for thumbnail: CGRect, pid: pid_t) -> CGRect? {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let center = CGPoint(x: thumbnail.midX, y: thumbnail.midY)
        return rows.lazy.compactMap { row -> CGRect? in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 400, rect.height >= 400, rect.contains(center) else { return nil }
            return rect
        }.first
    }

    private func place(_ thumbnail: AXUIElement, frame: CGRect, pid: pid_t) {
        let topology = DisplayTopology.read()
        guard topology.isExtended, let pointer = CGEvent(source: nil)?.location,
              let id = topology.display(at: pointer), let host = host(for: frame, pid: pid) else { return }
        let display = CGDisplayBounds(id)
        guard !ThumbnailPlacement.isPlaced(host: host, on: display) else { return }
        let target = ThumbnailPlacement.position(on: display, host: host.size, thumbnailHeight: frame.height)
        let written = setPosition(thumbnail, to: target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [log, weak self] in
            let moved = self?.host(for: CGRect(x: target.x + host.width - frame.width / 2, y: target.y + frame.height / 2,
                                               width: 1, height: 1), pid: pid)
            log.notice("缩略图移到显示器 \(id) 写入 \(written) 宿主 \(String(describing: moved), privacy: .public)")
        }
    }
}
