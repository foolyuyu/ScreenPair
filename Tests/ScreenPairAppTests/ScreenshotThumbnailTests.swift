import Carbon
import XCTest
@testable import ScreenPair

final class ScreenshotThumbnailTests: XCTestCase {
    func testOnlyTheThumbnailPresentingSystemKeysStartAWatch() {
        let chord: CGEventFlags = [.maskCommand, .maskShift]
        XCTAssertEqual(ScreenshotChord(keyCode: kVK_ANSI_3, flags: chord), .screen)
        XCTAssertEqual(ScreenshotChord(keyCode: kVK_ANSI_4, flags: chord), .selection)
        XCTAssertEqual(ScreenshotChord(keyCode: kVK_ANSI_5, flags: chord.union(.maskNumericPad)), .toolbar)
        XCTAssertNil(ScreenshotChord(keyCode: kVK_ANSI_3, flags: chord.union(.maskControl)))
        XCTAssertNil(ScreenshotChord(keyCode: kVK_ANSI_3, flags: [.maskCommand]))
        XCTAssertNil(ScreenshotChord(keyCode: kVK_ANSI_6, flags: chord))
        XCTAssertEqual(ScreenshotChord.screen.watchDuration, 5)
        XCTAssertEqual(ScreenshotChord.selection.watchDuration, 60)
    }

    /// Measured on macOS 26: a 1280×832 host on the built-in display and an 83.2 pt
    /// thumbnail. Writing (x, y) put the host at (x, y − 748.8).
    private func host(afterWriting point: CGPoint, host size: CGSize, thumbnailHeight: CGFloat) -> CGRect {
        CGRect(x: point.x, y: point.y - (size.height - thumbnailHeight), width: size.width, height: size.height)
    }

    func testMeasuredWriteMatchesTheModel() {
        let size = CGSize(width: 1280, height: 832)
        XCTAssertEqual(host(afterWriting: CGPoint(x: 1920, y: 248), host: size, thumbnailHeight: 83.2).origin.y, -500.8, accuracy: 1)
        XCTAssertEqual(host(afterWriting: CGPoint(x: 3127.23, y: 976.8), host: size, thumbnailHeight: 83.2).origin.y, 228, accuracy: 1)
    }

    func testHostLandsInTheBottomRightOfEveryArrangement() {
        let builtIn = CGRect(x: 0, y: 0, width: 1280, height: 832)
        let externals = [CGRect(x: 1280, y: -248, width: 1920, height: 1080),   // upper right
                         CGRect(x: -1920, y: 0, width: 1920, height: 1080),     // left
                         CGRect(x: -320, y: 832, width: 1920, height: 1080),    // below
                         CGRect(x: 0, y: -1440, width: 2560, height: 1440)]     // above
        for size in [builtIn.size, CGSize(width: 1920, height: 1080)] {
            for display in externals + [builtIn] {
                let point = ThumbnailPlacement.position(on: display, host: size, thumbnailHeight: 83.2)
                let placed = host(afterWriting: point, host: size, thumbnailHeight: 83.2)
                XCTAssertEqual(placed.maxX, display.maxX, accuracy: 0.01)
                XCTAssertEqual(placed.maxY, display.maxY, accuracy: 0.01)
                XCTAssertTrue(ThumbnailPlacement.isPlaced(host: placed, on: display))
                XCTAssertFalse(ThumbnailPlacement.isPlaced(host: placed, on: builtIn) && display != builtIn)
            }
        }
    }
}
