import Carbon
import XCTest
import ScreenPairCore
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

    func testASmallHostOffsetIsCorrectedOnceAndALargeOneIsLeftAlone() {
        let external = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
        let written = CGPoint(x: 1920, y: 997)
        let shifted = CGRect(x: 1936, y: 248, width: 1280, height: 832)
        XCTAssertEqual(ThumbnailPlacement.corrected(written, host: shifted, on: external), CGPoint(x: 1904, y: 997))
        XCTAssertNil(ThumbnailPlacement.corrected(written, host: shifted.offsetBy(dx: -16, dy: 0), on: external))
        XCTAssertNil(ThumbnailPlacement.corrected(written, host: CGRect(x: 0, y: 0, width: 1280, height: 832), on: external))
    }

    func testRepeatedNotificationsAndASecondShortcutCannotRewriteALiveThumbnail() {
        var presentation = ThumbnailPresentation<Int>()
        let small = CGSize(width: 52, height: 83)
        let full = CGSize(width: 128, height: 83)
        XCTAssertNil(presentation.destination(for: 1, size: small, pointer: 7))
        XCTAssertNil(presentation.destination(for: 1, size: full, pointer: 8))
        XCTAssertEqual(presentation.destination(for: 1, size: full, pointer: 8), 7)
        presentation.complete(1)
        presentation.cancel()
        presentation.retain([1, 2])
        XCTAssertNil(presentation.destination(for: 1, size: full, pointer: 8))
        XCTAssertNil(presentation.destination(for: 2, size: full, pointer: 8))
        XCTAssertEqual(presentation.destination(for: 2, size: full, pointer: 7), 8)
        presentation.retain([2])
        XCTAssertTrue(presentation.needsPlacement(1))
    }

    private let home = CGRect(x: 0, y: 0, width: 1280, height: 832)
    private let external = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
    private let first = CGRect(x: 1136, y: 732.8, width: 128, height: 83.2)
    private let reused = CGRect(x: -784, y: 484.8, width: 128, height: 83.2)
    private let placed = CGRect(x: 1920, y: 248, width: 1280, height: 832)

    func testCleanupDistinguishesAnEmptyHostFromAnInvalidOrReusedHandle() {
        let plan = ThumbnailPlacement(home: home, usable: external)
        XCTAssertEqual(plan.restorePosition(size: .zero, replacing: false), CGPoint(x: 0, y: 832))
        XCTAssertNil(plan.restorePosition(size: nil, replacing: true))
        XCTAssertNil(plan.restorePosition(size: first.size, replacing: false))
        XCTAssertNil(plan.restorePosition(size: home.size, replacing: true))
        XCTAssertEqual(plan.restorePosition(size: first.size, replacing: true), CGPoint(x: 0, y: 748.8))
    }

    func testOnlyAnUnchangedEmptyHostGetsAnAlternateRestorePoint() {
        let plan = ThumbnailPlacement(home: home, usable: external)
        let point = CGPoint(x: 0, y: 832)
        XCTAssertEqual(plan.restoreCorrection(point, before: placed, after: placed, empty: true), CGPoint(x: 1, y: 832))
        XCTAssertNil(plan.restoreCorrection(point, before: placed, after: placed, empty: false))
        XCTAssertNil(plan.restoreCorrection(point, before: placed, after: home, empty: true))
        XCTAssertNil(plan.restoreCorrection(point, before: placed, after: home.offsetBy(dx: 80, dy: 0), empty: true))
    }

    func testSameLocalFrameCanBePlacedOnAnotherDisplayAndCorrectedOnce() {
        var plan = ThumbnailPlacement(home: home, usable: external)
        XCTAssertEqual(plan.next(host: home, layer: first), .move(CGPoint(x: 1920, y: 996.8)))
        let shifted = placed.offsetBy(dx: 16, dy: 0)
        XCTAssertEqual(plan.next(host: shifted, layer: first), .move(CGPoint(x: 1904, y: 996.8)))
        var stuck = plan
        XCTAssertEqual(stuck.next(host: shifted, layer: first), .missed)
        // AX still reports the local frame, outside the external display's global bounds.
        XCTAssertEqual(plan.next(host: placed, layer: first), .placed)
        XCTAssertEqual(ThumbnailPlacement.position(on: home, host: placed.size, thumbnailHeight: 0),
                       CGPoint(x: 0, y: 832))
    }

    func testClippedReuseReturnsHomeAndOnlyMovesAgainAfterReflow() {
        var plan = ThumbnailPlacement(home: home, usable: external)
        XCTAssertEqual(plan.next(host: placed, layer: reused), .reset(CGPoint(x: 0, y: 748.8)))
        var clipped = plan
        XCTAssertEqual(clipped.next(host: home, layer: reused), .clipped)
        var refused = plan
        XCTAssertEqual(refused.next(host: placed, layer: reused), .missed)
        XCTAssertEqual(plan.next(host: home, layer: first), .move(CGPoint(x: 1920, y: 996.8)))
        XCTAssertEqual(plan.next(host: placed, layer: first), .placed)
        XCTAssertEqual(plan.next(host: placed, layer: reused), .missed)
    }

    func testClippedReuseAlsoRecoversWhenPointerHasReturnedToPrimary() {
        var plan = ThumbnailPlacement(home: home, usable: home)
        XCTAssertEqual(plan.next(host: placed, layer: reused), .reset(CGPoint(x: 0, y: 748.8)))
        XCTAssertEqual(plan.next(host: home.offsetBy(dx: 6, dy: 0), layer: reused), .reset(CGPoint(x: -6, y: 748.8)))
        XCTAssertEqual(plan.next(host: home, layer: first), .placed)
    }

    func testDisplacedUnclippedLayerIsCompensatedOnLeftAboveAndDockInsetDisplays() throws {
        let layer = first.offsetBy(dx: -320, dy: -100)
        for visible in [CGRect(x: -1920, y: 0, width: 1920, height: 1080),
                        CGRect(x: 0, y: -1440, width: 2560, height: 1440),
                        CGRect(x: 1280, y: 24, width: 1920, height: 990),
                        CGRect(x: 1280, y: 24, width: 1840, height: 1056)] {
            var plan = ThumbnailPlacement(home: home, usable: visible)
            let target = try XCTUnwrap(plan.destination(for: layer))
            let visual = layer.offsetBy(dx: target.minX, dy: target.minY)
            XCTAssertEqual(visual.maxX, visible.maxX - 16, accuracy: 0.01)
            XCTAssertEqual(visual.maxY, visible.maxY - 16, accuracy: 0.01)
            XCTAssertEqual(plan.next(host: target, layer: layer), .placed)
            XCTAssertNil(plan.destination(for: layer.offsetBy(dx: 0, dy: 117)))
            XCTAssertEqual(plan.next(host: external, layer: first), .missed)
        }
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
