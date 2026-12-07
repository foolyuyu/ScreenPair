import AppKit
import ImageIO
import XCTest
@testable import ScreenPair
import ScreenPairCore

final class AppIntegrationTests: XCTestCase {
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
