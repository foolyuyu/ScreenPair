import AppKit
import ImageIO
import XCTest
@testable import ScreenPair
import ScreenPairCore

final class AppIntegrationTests: XCTestCase {
    func testVideoLinkCanOpenTheHostPlayerOrReuseTheBrowserItActivated() {
        let web = OpenTarget(bundle: "browser", document: URL(string: "https://example.invalid/video"), existing: [], baselineKnown: false)
        let host = WindowFollowing.Source(pid: 1, protected: [], existing: [], sheets: [], canHandOff: true, openTarget: web)
        let window = AXUIElementCreateApplication(1)
        let player = WindowFollowing.Result(pid: 1, element: window, kind: .created)
        XCTAssertTrue(host.accepts(player, bundle: "video-app", focused: false, front: 1, activated: nil, age: 0.2))
        let browser = WindowFollowing.Result(pid: 2, element: window, kind: .focus)
        XCTAssertTrue(host.accepts(browser, bundle: "browser", focused: true, front: 2, activated: 2, age: 0.3))
        XCTAssertFalse(host.accepts(browser, bundle: "browser", focused: true, front: 2, activated: nil, age: 0.3))
    }

    func testPlainClicksProtectTheOriginalWindowAndIgnoreUnrelatedActivations() {
        // These handles are used only for identity comparisons; no AX messages are sent.
        let original = AXUIElementCreateApplication(1)
        let sibling = AXUIElementCreateApplication(2)
        let click = WindowFollowing.Source(pid: 1, protected: [original], existing: [original, sibling],
                                           sheets: [], canHandOff: false, openTarget: nil)
        let same = WindowFollowing.Result(pid: 1, element: original, kind: .focus)
        let different = WindowFollowing.Result(pid: 1, element: sibling, kind: .focus)
        let unrelated = WindowFollowing.Result(pid: 2, element: sibling, kind: .created)
        XCTAssertFalse(click.accepts(same, bundle: "app", focused: true, front: 1, activated: nil, age: 0))
        XCTAssertFalse(click.accepts(different, bundle: "app", focused: false, front: 1, activated: nil, age: 0))
        XCTAssertFalse(click.accepts(unrelated, bundle: "other", focused: true, front: 2, activated: 2, age: 0.2))
        XCTAssertTrue(click.accepts(different, bundle: "app", focused: true, front: 1, activated: nil, age: 0.2))
        XCTAssertFalse(click.accepts(different, bundle: "app", focused: true, front: 1, activated: nil, age: 10))
    }

    func testTwoCapturesAtSameInstantProduceDistinctReadablePNGs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bitmap = CGContext(data: nil, width: 32, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 32, height: 12))
        let sample = try XCTUnwrap(bitmap.makeImage())
        let now = Date()
        let urls = try [save(sample, to: folder, at: now), save(sample, to: folder, at: now)]
        XCTAssertNotEqual(urls[0], urls[1])
        for url in urls {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 32)
            XCTAssertEqual(image.height, 12)
        }
    }

    @MainActor func testSelectingWindowModeAndEscapeUseOnlyLocalViewEvents() throws {
        let view = SelectionView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        func key(_ code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                          isARepeat: false, keyCode: code))
        }
        var cancelled = false
        view.done = { target, _ in cancelled = target == nil }
        view.keyDown(with: try key(49))
        XCTAssertTrue(view.choosingWindow)
        view.keyDown(with: try key(49))
        XCTAssertFalse(view.choosingWindow)
        view.keyDown(with: try key(53))
        XCTAssertTrue(cancelled)
    }

    @MainActor func testAttachedDisplaysUseTheWindowServerCoordinateSpace() throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("No WindowServer display on this runner") }
        let displays = NSScreen.screens.map(displayInfo)
        XCTAssertEqual(Set(displays.map(\.id)).count, displays.count)
        for screen in NSScreen.screens {
            let info = displayInfo(screen)
            XCTAssertEqual(info.frame, CGDisplayBounds(displayID(screen)))
            XCTAssertTrue(info.frame.contains(info.usable))
        }
    }
}
