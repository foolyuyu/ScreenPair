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

/// screencaptureui 379.4.2 creates a transparent, level-24 window on screens[0].
/// AnnotationsThumbWindow.accessibilityFrame returns the thumbnail's *layer* rect
/// (or zero), without converting through the window. AX flips Y about the primary
/// screen, so this rect is in the coordinates of the host at its native position.
struct ThumbnailPlacement {
    let home: CGRect
    let usable: CGRect

    /// Moving a window translates its contents, but cannot unclip a layer outside it.
    /// Solve for the host that puts the actual layer 16 pt inside the usable corner.
    /// This also handles a reused host with a displaced but still visible layer.
    func destination(for layer: CGRect) -> CGRect? {
        guard !layer.isEmpty, home.contains(layer) else { return nil }
        let dx = usable.maxX - 16 - layer.maxX
        let dy = usable.maxY - 16 - layer.maxY
        guard usable.contains(layer.offsetBy(dx: dx, dy: dy)) else { return nil }
        return home.offsetBy(dx: dx, dy: dy)
    }

    /// AppKit's position setter uses the AX height, not the window height.
    /// After dismissal the controller is nil and the AX height is zero.
    static func position(on display: CGRect, host: CGSize, thumbnailHeight: CGFloat) -> CGPoint {
        CGPoint(x: display.maxX - host.width, y: display.maxY - thumbnailHeight)
    }

    static func corrected(_ written: CGPoint, host: CGRect, on display: CGRect) -> CGPoint? {
        let dx = display.maxX - host.maxX, dy = display.maxY - host.maxY
        guard abs(dx) <= 64, abs(dy) <= 64, !isPlaced(host: host, on: display) else { return nil }
        return CGPoint(x: written.x + dx, y: written.y + dy)
    }

    static func isPlaced(host: CGRect, on display: CGRect) -> Bool {
        abs(host.maxX - display.maxX) <= 2 && abs(host.maxY - display.maxY) <= 2
    }

    /// An idle callback must never pull an already replaced thumbnail back home.
    /// A new full-screen shot or disabling the feature can supersede a live layer.
    func restorePosition(size: CGSize?, replacing: Bool) -> CGPoint? {
        guard let size, size == .zero || (replacing && size.width > 0 && size.height > 0 &&
                                          size.width < 400 && size.height < 400) else { return nil }
        return Self.position(on: home, host: home.size, thumbnailHeight: size.height)
    }

    func restoreCorrection(_ point: CGPoint, before: CGRect, after: CGRect, empty: Bool) -> CGPoint? {
        guard !near(after, home) else { return nil }
        // An empty window already reports AXPosition (0, primary height). If
        // AppKit elided that exact assignment, try a distinct point within 1 pt.
        if empty && before == after { return CGPoint(x: point.x + 1, y: point.y) }
        return Self.corrected(point, host: after, on: home)
    }

    enum Action: Equatable {
        case move(CGPoint), reset(CGPoint), placed, clipped, missed
    }

    private(set) var triedReset = false
    private var last: (point: CGPoint, reset: Bool)?
    private var corrected = false

    init(home: CGRect, usable: CGRect) {
        self.home = home
        self.usable = usable
    }

    /// Every write is followed by a fresh AX + CG sample. Allow one trip home
    /// if clipped, one placement and one small correction per destination.
    mutating func next(host: CGRect, layer: CGRect) -> Action {
        guard host.size == home.size else { return .missed }
        let target = destination(for: layer)
        let goal = target ?? home
        if Self.isPlaced(host: host, on: goal) { return target == nil ? .clipped : .placed }
        let reset = target == nil
        let point: CGPoint
        if let last, last.reset == reset {
            guard !corrected, let adjustment = Self.corrected(last.point, host: host, on: goal) else { return .missed }
            point = adjustment
            corrected = true
        } else {
            if reset && triedReset { return .missed }
            if reset { triedReset = true }
            corrected = false
            point = Self.position(on: goal, host: host.size, thumbnailHeight: layer.height)
        }
        last = (point, reset)
        return target == nil ? .reset(point) : .move(point)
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

    static func read(pid: pid_t, home: CGRect, id: CGWindowID? = nil) -> [Self] {
        let options: CGWindowListOption = id == nil ? [.optionOnScreenOnly, .excludeDesktopElements] : .optionIncludingWindow
        let rows = CGWindowListCopyWindowInfo(options, id ?? kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  row[kCGWindowLayer as String] as? Int == 24,
                  let number = row[kCGWindowNumber as String] as? CGWindowID, id == nil || number == id,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw), bounds.size == home.size else { return nil }
            return Self(id: number, bounds: bounds)
        }
    }
}

/// Unlike windowFrame(), distinguish an empty AX window from a dead handle.
private func readThumbnailSize(_ window: AXUIElement) -> (size: CGSize?, error: AXError) {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &value)
    var size = CGSize.zero
    guard error == .success, let value, CFGetTypeID(value) == AXValueGetTypeID(),
          AXValueGetValue(value as! AXValue, .cgSize, &size) else { return (nil, error) }
    return (size, .success)
}

private func writeThumbnail(_ window: AXUIElement, _ point: CGPoint) -> AXError {
    var origin = point
    guard let value = AXValueCreate(.cgPoint, &origin) else { return .illegalArgument }
    return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
}

private func coordinates(_ point: CGPoint) -> String {
    String(format: "%.1f,%.1f", Double(point.x), Double(point.y))
}

/// Reference identity scopes delayed checks to a single presentation, even when
/// the same process, AX element and CGWindowID are all reused.
private final class ThumbnailVisit {
    let pid: pid_t
    let window: AXUIElement
    let hostID: CGWindowID
    let display: CGDirectDisplayID
    var placement: ThumbnailPlacement
    enum Phase { case presenting, dismissing, restoring }
    var phase = Phase.presenting
    var trace: String

    init(pid: pid_t, window: AXUIElement, host: ThumbnailHost, display: CGDirectDisplayID, placement: ThumbnailPlacement) {
        self.pid = pid
        self.window = window
        self.hostID = host.id
        self.display = display
        self.placement = placement
        trace = "pid=\(pid) cg=\(host.id) screen=\(display) home=\(placement.home) usable=\(placement.usable)"
    }

    var bounds: CGRect? {
        guard CGDisplayBounds(CGMainDisplayID()) == placement.home else { return nil }
        return ThumbnailHost.read(pid: pid, home: placement.home, id: hostID).first?.bounds
    }
}

final class ScreenshotThumbnail {
    static let bundleID = "com.apple.screencaptureui"
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var timer: Timer?
    private var retry: Timer?
    private var deadline: TimeInterval = 0
    private var miss = ""
    private var awaitingCreation = false
    private var presentation = ThumbnailPresentation<AXUIElement>()
    private var active: ThumbnailVisit?
    private var nativeOnly: CGWindowID?
    private let log = Logger(subsystem: "io.github.foolyuyu.ScreenPair", category: "screenshot-thumbnail")
    private(set) var isEnabled = false

    func enable(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            if observer == nil, let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first {
                observe(app.processIdentifier)
            }
        } else {
            if let visit = active, DisplayTopology.read().isExtended {
                restore(visit, replacing: true)
            }
            stopObserving()
            finish()
        }
    }

    func launched(_ pid: pid_t) {
        guard isEnabled else { return }
        observe(pid)
        watch(for: 5)
    }

    func terminated(_ pid: pid_t) {
        if observedPID == pid { stopObserving() }
    }

    func keyDown(_ key: Int, flags: CGEventFlags) {
        guard isEnabled else { return }
        if let chord = ScreenshotChord(keyCode: key, flags: flags) {
            // A rapid full-screen repeat can replace the old layer without an
            // idle interval. Return that host before the next convertRectFromScreen.
            // Do not do AX work in the event tap or reselect the old thumbnail.
            if let visit = active, chord == .screen || visit.phase == .dismissing {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active === visit else { return }
                    self.restore(visit, replacing: chord == .screen)
                }
            }
            watch(for: chord.watchDuration, replaceDeadline: true)
        } else if key == kVK_Escape { finish() }
    }

    private func observe(_ pid: pid_t) {
        guard observedPID != pid || observer == nil else { return }
        if observedPID != pid { stopObserving() }
        observedPID = pid
        var created: AXObserver?
        let status = AXObserverCreate(pid, { sender, element, notification, info in
            guard let info else { return }
            let owner = Unmanaged<ScreenshotThumbnail>.fromOpaque(info).takeUnretainedValue()
            guard sender === owner.observer else { return }
            if notification as String == kAXUIElementDestroyedNotification {
                owner.presentation.forget(element)
                if let visit = owner.active, visit.window == element { owner.retire(visit) }
            } else {
                if notification as String == kAXWindowCreatedNotification {
                    // A late notification for the poller's current candidate
                    // must not resample the pointer on a different display.
                    if owner.awaitingCreation && !owner.presentation.needsPlacement(element) {
                        owner.presentation.forget(element)
                    }
                    if let visit = owner.active, visit.window == element,
                       owner.awaitingCreation || visit.phase != .presenting { owner.active = nil }
                }
                owner.watch(for: 5)
            }
        }, &created)
        guard status == .success, let created else { scheduleRetry([status]); return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let app = applicationElement(pid)
        let names = [kAXWindowCreatedNotification, kAXUIElementDestroyedNotification, kAXFocusedWindowChangedNotification]
        let results = names.map { AXObserverAddNotification(created, app, $0 as CFString, context) }
        // At launch even a valid PID can return kAXErrorCannotComplete (-25204).
        guard results[0] == .success || results[2] == .success,
              !results.prefix(2).contains(.cannotComplete) else { scheduleRetry(results); return }
        retry?.invalidate(); retry = nil
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        if results.prefix(2).contains(where: { $0 != .success }) {
            log.notice("缩略图订阅不完整 pid=\(pid) created/destroyed/focus=\(results.map(\.rawValue), privacy: .public)")
        }
    }

    private func scheduleRetry(_ results: [AXError]) {
        guard retry == nil else { return }
        log.info("缩略图订阅重试 pid=\(self.observedPID ?? 0) AX=\(results.map(\.rawValue), privacy: .public)")
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.isEnabled, self.observer == nil,
                  let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first else {
                self?.retry?.invalidate(); self?.retry = nil; return
            }
            self.observe(app.processIdentifier)
        }
        RunLoop.main.add(timer, forMode: .common)
        retry = timer
    }

    private func stopObserving() {
        retry?.invalidate(); retry = nil
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        observedPID = nil
        active = nil
        nativeOnly = nil
        presentation = ThumbnailPresentation()
    }

    private func watch(for duration: TimeInterval, replaceDeadline: Bool = false) {
        let until = ProcessInfo.processInfo.systemUptime + duration
        if replaceDeadline {
            miss = ""
            awaitingCreation = true
            presentation.cancel()
        }
        deadline = replaceDeadline ? until : max(deadline, until)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func finish() {
        miss = ""
        awaitingCreation = false
        timer?.invalidate()
        timer = nil
        deadline = 0
        presentation.cancel()
    }

    private func poll() {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            if !miss.isEmpty { log.notice("缩略图超时 pid=\(self.observedPID ?? 0) observer=\(self.observer != nil) \(self.miss, privacy: .public)") }
            finish(); return
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first else {
            miss = "截图进程未运行"; return
        }
        let pid = app.processIdentifier
        if observedPID != pid || (retry == nil && observer == nil) { observe(pid) }
        guard let windows = attribute(applicationElement(pid), kAXWindowsAttribute) as? [AXUIElement] else {
            miss = "无法读取 AXWindows"; return
        }
        let dialogs = windows.filter { attribute($0, kAXSubroleAttribute) as? String == kAXSystemDialogSubrole }
        presentation.retain(Set(windows))
        var thumbnails: [(AXUIElement, CGRect)] = []
        for dialog in dialogs {
            if let frame = windowFrame(dialog) {
                if frame.width < 400, frame.height < 400 { thumbnails.append((dialog, frame)) }
            } else if readThumbnailSize(dialog).size == .zero {
                presentation.forget(dialog)
            }
        }
        guard thumbnails.count == 1, let (window, frame) = thumbnails.first else {
            miss = "windows=\(windows.count) dialogs=\(dialogs.count) thumbnails=\(thumbnails.count)"
            presentation.cancel(); return
        }
        guard presentation.needsPlacement(window) else {
            if awaitingCreation { miss = "等待旧缩略图替换 ax=\(frame)" }
            else { finish() }
            return
        }
        let topology = DisplayTopology.read()
        guard topology.isExtended else {
            log.notice("缩略图跳过 pid=\(pid) 可用桌面数=\(topology.displays.count)")
            finish(); return
        }
        let pointer = CGEvent(source: nil).flatMap { topology.display(at: $0.location) }
        guard let id = presentation.destination(for: window, size: frame.size, pointer: pointer) else {
            miss = "等待指针或尺寸稳定 ax=\(frame)"; return
        }
        guard let screen = screenWithID(id) else { miss = "目标屏已断开 id=\(id)"; return }
        let home = CGDisplayBounds(CGMainDisplayID())
        let hosts = ThumbnailHost.read(pid: pid, home: home)
        guard hosts.count == 1, let host = hosts.first else {
            miss = "ax=\(frame) level24=\(hosts.map(\.bounds)) home=\(home)"; return
        }
        presentation.complete(window)
        finish()
        let plan = ThumbnailPlacement(home: home, usable: displayInfo(screen).usable)
        let visit = ThumbnailVisit(pid: pid, window: window, host: host, display: id, placement: plan)
        active = visit
        advance(visit, host: host.bounds, layer: frame)
    }

    private func advance(_ visit: ThumbnailVisit, host: CGRect, layer: CGRect) {
        visit.trace += " cg@\(coordinates(host.origin)) ax=\(layer)"
        let action = visit.placement.next(host: host, layer: layer)
        let point: CGPoint
        switch action {
        case .move(let target):
            // If idle restoration failed, don't poison successive shots. A
            // confirmed in-place reflow is also safe to follow on this host.
            if nativeOnly == visit.hostID && !visit.placement.triedReset {
                log.notice("缩略图保留系统位置 \(visit.trace, privacy: .public)")
                active = nil
                return
            }
            point = target
            visit.trace += " move"
        case .reset(let target):
            point = target
            visit.trace += " reset"
        case .placed, .clipped, .missed:
            log.notice("缩略图 \(String(describing: action), privacy: .public) \(visit.trace, privacy: .public)")
            if near(host, visit.placement.home) { active = nil }
            else { checkForDismissal(visit) }
            return
        }

        let result = writeThumbnail(visit.window, point)
        visit.trace += "@\(coordinates(point)):\(result.rawValue)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.active === visit, visit.phase == .presenting else { return }
            guard let bounds = visit.bounds, DisplayTopology.read().isExtended,
                  let screen = screenWithID(visit.display), displayInfo(screen).usable == visit.placement.usable else {
                self.log.notice("缩略图宿主或桌面变化 \(visit.trace, privacy: .public)")
                self.checkForDismissal(visit)
                return
            }
            guard let frame = windowFrame(visit.window), frame.size == layer.size else {
                self.log.notice("缩略图已消失或尺寸变化 \(visit.trace, privacy: .public)")
                self.checkForDismissal(visit)
                return
            }
            self.advance(visit, host: bounds, layer: frame)
        }
    }

    /// A launch-time subscription gap must not leave a translated host behind.
    private func checkForDismissal(_ visit: ThumbnailVisit) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.active === visit, visit.phase == .presenting else { return }
            if let size = readThumbnailSize(visit.window).size, size != .zero {
                self.checkForDismissal(visit)
            } else {
                self.retire(visit)
            }
        }
    }

    /// Cleanup clears thumbnailCtrl, posts AXUIElementDestroyed on windows[0],
    /// then animates out the old layer (default 0.5s). The NSWindow itself survives.
    private func retire(_ visit: ThumbnailVisit) {
        guard visit.phase == .presenting else { return }
        visit.phase = .dismissing
        presentation.forget(visit.window)
        let delay = awaitingCreation ? 0 : 0.55
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.active === visit else { return }
            self.restore(visit, replacing: false)
        }
    }

    private func restore(_ visit: ThumbnailVisit, replacing: Bool) {
        guard visit.phase != .restoring else { return }
        active = nil
        guard let before = visit.bounds else {
            log.notice("缩略图归位时宿主已变化 pid=\(visit.pid) cg=\(visit.hostID)")
            return
        }
        let home = visit.placement.home
        guard !near(before, home) else { return }
        var window = visit.window
        let reading = readThumbnailSize(window)
        var size = reading.size
        var source = replacing ? "repeat" : "idle"
        if size == nil {
            // AX may have retired the old reference. Reacquire only the unique
            // empty dialog of this process, never an editor or the capture bar.
            let windows = attribute(applicationElement(visit.pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
            let dialogs = windows.filter { attribute($0, kAXSubroleAttribute) as? String == kAXSystemDialogSubrole }
            source += " AXSize=\(reading.error.rawValue) windows=\(windows.count) dialogs=\(dialogs.count)"
            if dialogs.count == 1, let fresh = dialogs.first, readThumbnailSize(fresh).size == .zero {
                window = fresh
                size = .zero
                source += " fresh"
            }
        }
        guard let point = visit.placement.restorePosition(size: size, replacing: replacing && visit.phase == .presenting),
              let size else {
            log.notice("缩略图归位跳过 pid=\(visit.pid) cg=\(visit.hostID) \(source, privacy: .public) size=\(String(describing: size), privacy: .public)")
            if size == nil { nativeOnly = visit.hostID }
            return
        }
        let result = writeThumbnail(window, point)
        let trace = "pid=\(visit.pid) cg=\(visit.hostID) \(source) h=\(size.height) cg@\(coordinates(before.origin)) @\(coordinates(point)):\(result.rawValue)"
        // Give WindowServer time to publish the move. Never correct a newer presentation.
        active = visit
        visit.phase = .restoring
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.active === visit else { return }
            let after = visit.bounds
            guard let actual = after,
                  let correction = visit.placement.restoreCorrection(point, before: before, after: actual, empty: size == .zero),
                  readThumbnailSize(window).size == size else {
                self.finishRestore(visit, after: after, trace: trace)
                return
            }
            let status = writeThumbnail(window, correction)
            let detail = trace + " cg@\(coordinates(actual.origin)) adjust@\(coordinates(correction)):\(status.rawValue)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, self.active === visit else { return }
                self.finishRestore(visit, after: visit.bounds, trace: detail)
            }
        }
    }

    private func finishRestore(_ visit: ThumbnailVisit, after: CGRect?, trace: String) {
        active = nil
        let restored = after.map { near($0, visit.placement.home) } ?? false
        nativeOnly = restored ? nil : visit.hostID
        log.notice("缩略图归位 \(restored) \(trace, privacy: .public) cg@\(after.map { coordinates($0.origin) } ?? "nil", privacy: .public)")
    }

    deinit { stopObserving(); timer?.invalidate() }
}
