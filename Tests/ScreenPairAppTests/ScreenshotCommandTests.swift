import AppKit
import Carbon
import ImageIO
import ScreenPairCore
import ScreenCaptureKit
import XCTest
@testable import ScreenPair

@MainActor final class ScreenshotCommandTests: XCTestCase {
    private func click(_ screen: NSScreen, in history: InteractionDisplay, at time: TimeInterval) throws {
        let bounds = CGDisplayBounds(displayID(screen))
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let input = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                               mouseCursorPosition: CGPoint(x: bounds.midX, y: bounds.midY), mouseButton: .left))
            input.timestamp = UInt64(time * 1e9)
            history.receive(type, event: input, deferred: true)
        }
    }

    // Deliver an event inside the XCTest process, through ScreenPair's installed Carbon
    // handler. This does not post a global key or take over the user's keyboard.
    private func send(_ command: ScreenshotCommand, at time: TimeInterval) throws {
        var event: EventRef?
        XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), time, 0, &event), noErr)
        let keyEvent = try XCTUnwrap(event)
        defer { ReleaseEvent(keyEvent) }
        var key = EventHotKeyID(signature: 0x53505231, id: command.rawValue)
        XCTAssertEqual(SetEventParameter(keyEvent, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                         MemoryLayout<EventHotKeyID>.size, &key), noErr)
        XCTAssertEqual(SendEventToEventTarget(keyEvent, GetApplicationEventTarget()), noErr)
    }

    private func waitForPreview(_ shots: Screenshots) async throws -> NSPanel {
        for _ in 0..<150 {
            if let preview = shots.preview.panel { return preview }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        throw CaptureTimeout.noPreview
    }
    private enum CaptureTimeout: Error { case noPreview }

    func testBothShortcutCommandsProduceOnePNGAndFirstPresentOnTheirSelectedScreen() async throws {
        try await checkCommands(live: false)
    }

    func testShortcutPipelineWithRealScreenCaptureKitPixels() async throws {
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, CGPreflightScreenCaptureAccess(), !locked else {
            throw XCTSkip("The real capture requires an unlocked, authorized test desktop")
        }
        try await checkCommands(live: true)
    }

    private func checkCommands(live: Bool) async throws {
        _ = NSApplication.shared
        let screens = DisplayTopology.screens
        guard !screens.isEmpty else { throw XCTSkip("No WindowServer display") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shots: Screenshots
        if live { shots = Screenshots(directory: folder) }
        else {
            shots = Screenshots(directory: folder) { target in
                let size = target.area?.size ?? CGSize(width: 90, height: 70)
                let bitmap = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                return try XCTUnwrap(bitmap.makeImage())
            }
        }
        defer { shots.cancel() }
        var targetScreen = screens[0]
        var presentations = 0
        var reads = 0
        shots.didReadDisplay = { reads += 1 }
        shots.present = { panel in
            // Inspect geometry at the first order request, leaving the user's desktop untouched.
            presentations += 1
            XCTAssertEqual(panel.screen.map(displayID), displayID(targetScreen))
            if panel is SelectionPanel {
                XCTAssertEqual(panel.frame, targetScreen.frame)
                XCTAssertEqual(panel.animationBehavior, .none)
            }
            else { XCTAssertTrue(targetScreen.visibleFrame.contains(panel.frame)) }
        }
        shots.errorHandler = { error, _ in XCTFail(error.localizedDescription) }
        func center(_ screen: NSScreen) -> CGPoint {
            let frame = CGDisplayBounds(displayID(screen))
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        var pointer = center(screens[0])
        let history = InteractionDisplay(pointer: { pointer }), shortcuts = ScreenshotShortcuts()
        shortcuts.bind(to: history) { command, id, _ in shots.begin(command, on: id) }
        do { try shortcuts.select(.alternate) } catch { throw XCTSkip("Alternate test chord is already in use: \(error)") }
        defer { try? shortcuts.select(.off) }
        var files = Set<URL>()
        for (index, origin) in screens.enumerated() {
            targetScreen = origin
            let other = screens[(index + 1) % screens.count]
            for command: ScreenshotCommand in [.full, .area] {
                let time = GetCurrentEventTime()
                try click(other, in: history, at: time - 0.002)
                pointer = center(origin)
                try send(command, at: time)
                pointer = center(other) // neither the capture nor its preview may switch mid-command
                if command == .area {
                    let picker = try XCTUnwrap(shots.picker)
                    let view = try XCTUnwrap(picker.contentView as? SelectionView)
                    func mouse(_ type: NSEvent.EventType, x: Int, y: Int) throws -> NSEvent {
                        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: time,
                                                        windowNumber: picker.windowNumber, context: nil, eventNumber: 0,
                                                        clickCount: 1, pressure: 1))
                    }
                    view.mouseDown(with: try mouse(.leftMouseDown, x: 20, y: 20))
                    view.mouseUp(with: try mouse(.leftMouseUp, x: 68, y: 52))
                }
                let preview = try await waitForPreview(shots)
                let urls = Set(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))
                let added = urls.subtracting(files)
                XCTAssertEqual(added.count, 1)
                let url = try XCTUnwrap(added.first)
                let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
                let scale: CGFloat = live ? origin.backingScaleFactor : 1
                let full = live ? CGDisplayBounds(displayID(origin)).size : CGSize(width: 90, height: 70)
                let expected = command == .full ? full : CGSize(width: 48, height: 32)
                XCTAssertEqual(image.width, Int((expected.width * scale).rounded()))
                XCTAssertEqual(image.height, Int((expected.height * scale).rounded()))
                XCTAssertEqual(preview.frame, previewFrame(in: origin.visibleFrame, image: CGSize(width: image.width, height: image.height)))
                files = urls
            }
        }
        XCTAssertEqual(presentations, 3 * screens.count)
        XCTAssertEqual(reads, 2 * screens.count)
        let time = GetCurrentEventTime()
        pointer = center(targetScreen)
        try send(.area, at: time + 0.0001)
        let picker = try XCTUnwrap(shots.picker)
        let view = try XCTUnwrap(picker.contentView as? SelectionView)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time,
            windowNumber: picker.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))
        view.keyDown(with: escape)
        XCTAssertNil(shots.picker)
        XCTAssertNil(shots.preview.panel)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, files.count)
    }

    func testCancelledCaptureCannotSaveOrReportALateFailure() async throws {
        guard let screen = DisplayTopology.screens.first else { throw XCTSkip("No WindowServer display") }
        var response: CheckedContinuation<CGImage, Error>?
        let shots = Screenshots { _ in try await withCheckedThrowingContinuation { response = $0 } }
        shots.errorHandler = { _, _ in XCTFail("Error from cancelled capture") }
        shots.present = { _ in XCTFail("Presentation after cancellation") }
        shots.begin(.full, on: displayID(screen))
        await Task.yield()
        let pending = try XCTUnwrap(response)
        shots.cancel()
        pending.resume(throwing: ShotError.missingScreen)
        await Task.yield()
        XCTAssertNil(shots.preview.panel)
    }

    func testUnavailableCaptureReleasesBothBindingsAndRemembersThePreference() throws {
        let a = DisplayTopology.Output(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 2, available: true, mirrorOf: 0)
        let b = DisplayTopology.Output(id: 2, frame: CGRect(x: 800, y: 0, width: 800, height: 600), scale: 1, available: true, mirrorOf: 0)
        let dual = DisplayTopology([a, b])
        var access = CaptureAccess()
        let keys = ScreenshotShortcuts()
        defer { try? keys.select(.off) }
        access.observe(preflight: false)
        for mode in [ShortcutMode.standard, .alternate] {
            XCTAssertEqual(access.shortcutMode(mode, on: dual), .off)
        }
        // A direct ScreenCaptureKit read may succeed while preflight still says no.
        access.recordCapture(true, preflight: false)
        access.observe(preflight: false)
        XCTAssertEqual(access.shortcutMode(.standard, on: dual), .standard)
        XCTAssertEqual(access.shortcutMode(.off, on: dual), .off)
        XCTAssertEqual(access.shortcutMode(.standard, on: DisplayTopology([])), .off)
        do { try keys.select(access.shortcutMode(.alternate, on: dual)) }
        catch { throw XCTSkip("Alternate test chord is already in use") }
        access.recordCapture(false, preflight: true)
        access.observe(preflight: true)
        try keys.select(access.shortcutMode(.alternate, on: dual))
        XCTAssertEqual(keys.mode, .off)
        let other = ScreenshotShortcuts()
        try other.select(.alternate)
        try other.select(.off)
        access.observe(preflight: false)
        access.observe(preflight: true)
        try keys.select(access.shortcutMode(.alternate, on: dual))
        XCTAssertEqual(keys.mode, .alternate)
        access.observe(preflight: false)
        XCTAssertEqual(access.shortcutMode(.alternate, on: dual), .off)
    }

    func testOnlyAnActualPermissionDenialDisablesCapture() {
        XCTAssertTrue(CaptureAccess.isDenial(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)))
        XCTAssertFalse(CaptureAccess.isDenial(NSError(domain: NSCocoaErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)))
        XCTAssertFalse(CaptureAccess.isDenial(ShotError.missingWindow))
    }

    func testSecondKeyConflictReleasesFirstKeyAndPermitsRetry() throws {
        _ = NSApplication.shared
        func reserve(_ key: Int) -> EventHotKeyRef? {
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(UInt32(key), ShortcutMode.alternate.modifiers,
                EventHotKeyID(signature: 0x54455354, id: UInt32(key)), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
            return result == noErr ? ref : nil
        }
        guard let blocked = reserve(kVK_ANSI_4) else { throw XCTSkip("Alternate test chord is already in use") }
        let shortcuts = ScreenshotShortcuts()
        XCTAssertThrowsError(try shortcuts.select(.alternate))
        XCTAssertEqual(shortcuts.mode, .off)
        let first = reserve(kVK_ANSI_3)
        if let first { UnregisterEventHotKey(first) }
        UnregisterEventHotKey(blocked)
        XCTAssertNotNil(first)
        try shortcuts.select(.alternate)
        XCTAssertEqual(shortcuts.mode, .alternate)
        try shortcuts.select(.off)
    }
}

extension ScreenshotCommandTests {
    func testStandardChordsConsumeExactlyOnePressAndReleaseOnlyWhenHandled() throws {
        var keys = StandardScreenshotKeys()
        var commands: [ScreenshotCommand] = []
        var available = true
        let chord: CGEventFlags = [.maskCommand, .maskShift]
        func consume(_ key: Int, _ type: CGEventType, _ flags: CGEventFlags, repeatKey: Bool = false) throws -> Bool {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: type == .keyDown))
            event.flags = flags
            event.timestamp = 2_000_000_000
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
            return keys.consume(type, event) { command, time in
                XCTAssertEqual(time, 2)
                guard available else { return false }
                commands.append(command)
                return true
            }
        }
        for key in [kVK_ANSI_3, kVK_ANSI_4] {
            XCTAssertFalse(try consume(key, .keyDown, chord, repeatKey: true))
            XCTAssertTrue(try consume(key, .keyDown, chord.union(.maskAlphaShift)))
            XCTAssertTrue(try consume(key, .keyDown, [], repeatKey: true))
            XCTAssertTrue(try consume(key, .keyUp, []))
            XCTAssertFalse(try consume(key, .keyUp, chord))
            for flags in [CGEventFlags(), .maskCommand, chord.union(.maskControl),
                          chord.union(.maskAlternate), chord.union(.maskSecondaryFn)] {
                XCTAssertFalse(try consume(key, .keyDown, flags))
                XCTAssertFalse(try consume(key, .keyUp, flags))
            }
        }
        XCTAssertFalse(try consume(kVK_ANSI_5, .keyDown, chord))
        available = false
        XCTAssertFalse(try consume(kVK_ANSI_4, .keyDown, chord))
        XCTAssertFalse(try consume(kVK_ANSI_4, .keyUp, chord))
        XCTAssertEqual(commands, [.full, .area])
    }

    func testStandardModeAddsOneKeyboardFilterAndReleasesItOnSingleDesktop() throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("Inspecting an active keyboard filter requires Accessibility") }
        func filterIDs() -> Set<UInt32> {
            var count: UInt32 = 0
            XCTAssertEqual(CGGetEventTapList(0, nil, &count), .success)
            var taps = [CGEventTapInformation](repeating: .init(), count: Int(count) + 8)
            XCTAssertEqual(CGGetEventTapList(UInt32(taps.count), &taps, &count), .success)
            let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
            return Set(taps.prefix(Int(count)).filter { tap in
                tap.tappingProcess == getpid() && tap.enabled && tap.options == .defaultTap &&
                tap.tapPoint == .cgSessionEventTap && tap.eventsOfInterest & mask == mask
            }.map(\.eventTapID))
        }
        // No command is bound, so this observer passes through every real keystroke.
        let before = filterIDs()
        let keys = ScreenshotShortcuts()
        defer { try? keys.select(.off) }
        var access = CaptureAccess()
        access.recordCapture(true, preflight: true)
        let a = DisplayTopology.Output(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 2, available: true, mirrorOf: 0)
        let b = DisplayTopology.Output(id: 2, frame: a.frame.offsetBy(dx: 800, dy: 0), scale: 1, available: true, mirrorOf: 0)
        let c = DisplayTopology.Output(id: 3, frame: b.frame.offsetBy(dx: 800, dy: 0), scale: 1, available: true, mirrorOf: 0)
        for outputs in [[a, b], [a, b, c], [b, c], [c], [a, c], [a]] {
            try keys.select(access.shortcutMode(.standard, on: DisplayTopology(outputs)))
            XCTAssertEqual(filterIDs().subtracting(before).count, outputs.count > 1 ? 1 : 0)
        }
    }

    func testExtendedDesktopSwitchesBothHotkeysWithTheActualWorkspace() throws {
        func output(_ id: UInt32, x: CGFloat, available: Bool = true, mirrors: UInt32 = 0) -> DisplayTopology.Output {
            .init(id: id, frame: CGRect(x: x, y: 0, width: 800, height: 600), scale: 1, available: available, mirrorOf: mirrors)
        }
        let laptop = output(1, x: 0), external = output(2, x: 800), third = output(3, x: -800)
        var access = CaptureAccess()
        access.recordCapture(true, preflight: true)
        let keys = ScreenshotShortcuts()
        defer { try? keys.select(.off) }
        let cases: [([DisplayTopology.Output], Bool)] = [
            ([laptop], false), ([laptop, external], true), ([laptop], false),
            ([output(1, x: 0, available: false), external], false), ([external], false),
            ([laptop, output(2, x: 800, mirrors: 1)], false),
            ([laptop, output(2, x: 0)], false), ([], false),
            ([laptop, output(2, x: 0, mirrors: 1), third], true),
            ([external, laptop], true), ([laptop], false)
        ]
        for (outputs, extended) in cases {
            let desktop = DisplayTopology(outputs)
            XCTAssertEqual(desktop.isExtended, extended)
            XCTAssertEqual(access.shortcutMode(.standard, on: desktop), extended ? .standard : .off)
            XCTAssertEqual(access.shortcutMode(.off, on: desktop), .off)
            do { try keys.select(access.shortcutMode(.alternate, on: desktop)) }
            catch { throw XCTSkip("Alternate test chord is already in use") }
            XCTAssertEqual(keys.mode, extended ? .alternate : .off)
        }
    }
}
