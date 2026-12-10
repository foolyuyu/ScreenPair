import AppKit
import Carbon
import OSLog
import ScreenPairCore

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

    static func requiredPosition(on display: Display, host: CGRect, thumbnailHeight: CGFloat) -> CGPoint? {
        guard !isPlaced(host: host, on: display.usable) else { return nil }
        return position(on: display.usable, host: host.size, thumbnailHeight: thumbnailHeight)
    }

    static func hostIndex(for thumbnail: CGRect, in bounds: [CGRect]) -> Int? {
        let aligned = bounds.indices.filter { isPlaced(host: thumbnail, on: bounds[$0]) }
        let center = CGPoint(x: thumbnail.midX, y: thumbnail.midY)
        let matches = aligned.isEmpty ? bounds.indices.filter { bounds[$0].contains(center) } : aligned
        return matches.count == 1 ? matches[0] : nil
    }

    static func isPlaced(host: CGRect, on display: CGRect) -> Bool {
        abs(host.maxX - display.maxX) <= 2 && abs(host.maxY - display.maxY) <= 2
    }
}

/// An AX element can be announced by both the keyboard watch and several AX
/// notifications. Keep its identity after a write, until that presentation disappears.
struct ThumbnailPresentation<ID: Hashable> {
    private var handled = Set<ID>()
    private var candidate: (id: ID, size: CGSize, display: CGDirectDisplayID)?

    mutating func retain(_ windows: Set<ID>) {
        handled.formIntersection(windows)
        if let candidate, !windows.contains(candidate.id) { self.candidate = nil }
    }

    mutating func forget(_ id: ID) {
        handled.remove(id)
        if candidate?.id == id { candidate = nil }
    }

    mutating func cancel() { candidate = nil }

    func needsPlacement(_ id: ID) -> Bool { !handled.contains(id) }

    mutating func destination(for id: ID, size: CGSize, pointer: CGDirectDisplayID?) -> CGDirectDisplayID? {
        guard needsPlacement(id) else { return nil }
        if candidate?.id != id {
            candidate = pointer.map { (id, size, $0) }
            return nil
        }
        guard candidate?.size == size else { candidate?.size = size; return nil }
        return candidate?.display
    }

    mutating func complete(_ id: ID) {
        handled.insert(id)
        candidate = nil
    }
}

private struct ThumbnailHost {
    let id: CGWindowID
    let bounds: CGRect

    init?(_ row: [String: Any], pid: pid_t) {
        guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              let id = row[kCGWindowNumber as String] as? CGWindowID,
              let raw = row[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw),
              bounds.width > 400, bounds.height > 400 else { return nil }
        self.id = id
        self.bounds = bounds
    }
}

final class ScreenshotThumbnail {
    static let bundleID = "com.apple.screencaptureui"
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var timer: Timer?
    private var deadline: TimeInterval = 0
    private var presentation = ThumbnailPresentation<AXUIElement>()
    private let log = Logger(subsystem: "io.github.foolyuyu.ScreenPair", category: "screenshot-thumbnail")
    private(set) var isEnabled = false

    func enable(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            if observer == nil, let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first {
                observe(app.processIdentifier)
            }
        } else {
            stopObserving()
            finish()
        }
    }

    func launched(_ pid: pid_t) {
        guard isEnabled else { return }
        observe(pid)
        // The first window can already exist when Workspace reports the launch.
        watch(for: 5)
    }

    func terminated(_ pid: pid_t) {
        if observedPID == pid {
            stopObserving()
            presentation = ThumbnailPresentation()
        }
    }

    func keyDown(_ key: Int, flags: CGEventFlags) {
        guard isEnabled else { return }
        if let chord = ScreenshotChord(keyCode: key, flags: flags) {
            // A new screenshot is a new presentation even if macOS reuses the element.
            presentation = ThumbnailPresentation()
            watch(for: chord.watchDuration, replaceDeadline: true)
        } else if key == kVK_Escape { finish() }
    }

    private func observe(_ pid: pid_t) {
        guard observedPID != pid || observer == nil else { return }
        if observedPID != pid { stopObserving() }
        observedPID = pid
        var created: AXObserver?
        guard AXObserverCreate(pid, { sender, element, notification, info in
            guard let info else { return }
            let owner = Unmanaged<ScreenshotThumbnail>.fromOpaque(info).takeUnretainedValue()
            guard sender === owner.observer else { return }
            if notification as String == kAXUIElementDestroyedNotification {
                owner.presentation.forget(element)
            } else { owner.watch(for: 5) }
        }, &created) == .success, let created else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let app = applicationElement(pid)
        let names = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification]
        let registrations = names.map { AXObserverAddNotification(created, app, $0 as CFString, context) }
        guard registrations.contains(.success) else { return } // Retry on refresh.
        AXObserverAddNotification(created, app, kAXUIElementDestroyedNotification as CFString, context)
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    private func stopObserving() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        observedPID = nil
    }

    private func watch(for duration: TimeInterval, replaceDeadline: Bool = false) {
        let until = ProcessInfo.processInfo.systemUptime + duration
        deadline = replaceDeadline ? until : max(deadline, until)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        deadline = 0
        presentation.cancel()
    }

    private func poll() {
        guard ProcessInfo.processInfo.systemUptime < deadline else { finish(); return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first else { return }
        let pid = app.processIdentifier
        if observedPID != pid { observe(pid) }
        guard let windows = attribute(applicationElement(pid), kAXWindowsAttribute) as? [AXUIElement] else { return }
        presentation.retain(Set(windows))
        guard let (window, frame) = windows.lazy.compactMap({ window -> (AXUIElement, CGRect)? in
            guard self.presentation.needsPlacement(window),
                  attribute(window, kAXSubroleAttribute) as? String == kAXSystemDialogSubrole,
                  let frame = windowFrame(window), frame.width < 400, frame.height < 400 else { return nil }
            return (window, frame)
        }).first else { presentation.cancel(); return }
        let topology = DisplayTopology.read()
        guard topology.isExtended else { finish(); return }
        let pointer = CGEvent(source: nil).flatMap { topology.display(at: $0.location) }
        guard let id = presentation.destination(for: window, size: frame.size, pointer: pointer),
              let screen = screenWithID(id), let host = host(for: frame, pid: pid) else { return }
        let display = displayInfo(screen)
        presentation.complete(window)
        finish()
        guard let target = ThumbnailPlacement.requiredPosition(on: display, host: host.bounds, thumbnailHeight: frame.height) else { return }
        let written = setPosition(window, to: target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [log] in
            let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, host.id) as? [[String: Any]]
            let actual = rows?.first.flatMap { ThumbnailHost($0, pid: pid)?.bounds }
            let aligned = actual.map { ThumbnailPlacement.isPlaced(host: $0, on: display.usable) } ?? false
            log.notice("缩略图移到显示器 \(id) 写入 \(written) 对齐 \(aligned) 宿主 \(String(describing: actual), privacy: .public)")
        }
    }

    private func host(for thumbnail: CGRect, pid: pid_t) -> ThumbnailHost? {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let hosts = rows.compactMap { ThumbnailHost($0, pid: pid) }
        return ThumbnailPlacement.hostIndex(for: thumbnail, in: hosts.map(\.bounds)).map { hosts[$0] }
    }

    deinit { stopObserving(); timer?.invalidate() }
}
