import CoreGraphics
import XCTest
@testable import ScreenPairCore

final class DisplayTests: XCTestCase {
    let laptop = Display(id: "internal", frame: CGRect(x: 0, y: 0, width: 1280, height: 832),
                         usable: CGRect(x: 0, y: 25, width: 1280, height: 760))
    let desk = Display(id: "external", frame: CGRect(x: -1920, y: -320, width: 1920, height: 1080),
                       usable: CGRect(x: -1920, y: -296, width: 1920, height: 1020))

    func testMoveBottomRightFromLaptopToOffsetExternal() {
        let source = CGRect(x: 480, y: 285, width: 800, height: 500)
        XCTAssertEqual(desk.fit(source, from: laptop), CGRect(x: -800, y: 224, width: 800, height: 500))
    }

    func testOversizedWindowFitsBetweenMenuBarAndDock() {
        XCTAssertEqual(laptop.fit(desk.usable, from: desk), laptop.usable)
    }

    func testSpanningWindowUsesLargestOverlap() {
        let w = CGRect(x: -20, y: 100, width: 160, height: 100)
        XCTAssertEqual(Display.containingMost(of: w, in: [desk, laptop])?.id, laptop.id)
        XCTAssertNil(Display.containingMost(of: w.offsetBy(dx: 10000, dy: 0), in: [laptop, desk]))
    }

    func testCropStopsAtStartingDisplayAndConvertsYAxis() {
        let area = clippedSelection(from: CGPoint(x: 1800, y: 300), to: CGPoint(x: 2200, y: 100),
                                    bounds: CGRect(origin: .zero, size: desk.frame.size))!
        XCTAssertEqual(topDownRect(area, height: desk.frame.height), CGRect(x: 1800, y: 780, width: 120, height: 200))
    }

    func testReconnectPreservesAnIntentionallySpanningWindow() {
        let spanning = CGRect(x: -100, y: 200, width: 800, height: 400)
        XCTAssertEqual(laptop.restoring(spanning, from: laptop), spanning)
    }

    func testAnOrphanedWindowCanBeBroughtBackAfterUnplugging() {
        let orphan = CGRect(x: -2500, y: 20, width: 600, height: 450)
        XCTAssertFalse(Display.titleBarReachable(orphan, on: [laptop]))
        XCTAssertTrue(Display.titleBarReachable(laptop.centeredFrame(for: orphan.size), on: [laptop]))
        XCTAssertEqual(laptop.centeredFrame(for: desk.frame.size), laptop.usable)
    }

    func testNoAreaOnClick() {
        XCTAssertNil(clippedSelection(from: .zero, to: .zero, bounds: laptop.frame))
    }

    func testPreviewOnTheSameScreenInBothArrangements() {
        for screen in [desk, laptop] {
            let preview = previewFrame(in: screen.usable, image: CGSize(width: 3840, height: 2160))
            XCTAssertTrue(screen.usable.contains(preview))
            XCTAssertEqual(preview.maxX, screen.usable.maxX - 18)
            XCTAssertEqual(preview.minY, screen.usable.minY + 16)
        }
    }

    func testNormalDockClickAndSecondaryWindowAreEligible() {
        XCTAssertTrue(WindowEligibility.shouldMove(standard: true, minimized: false, fullscreen: false, isOrigin: false))
        XCTAssertTrue(ClickGesture(at: .zero).qualifies(at: CGPoint(x: 1, y: 1), modified: false))
    }

    func testOriginalWindowAndNonstandardWindowsStayPut() {
        for flags in [(false, false, false, false), (true, true, false, false),
                      (true, false, true, false), (true, false, false, true)] {
            XCTAssertFalse(WindowEligibility.shouldMove(standard: flags.0, minimized: flags.1,
                                                        fullscreen: flags.2, isOrigin: flags.3))
        }
    }

    func testDraggingAwayThenBackAndModifierClickAreIgnored() {
        var gesture = ClickGesture(at: .zero)
        XCTAssertFalse(gesture.qualifies(at: .zero, modified: true))
        gesture.track(CGPoint(x: 30, y: 0))
        XCTAssertFalse(gesture.qualifies(at: .zero, modified: false))
    }

    func testControlBoundsDistinguishMovementInsideATileFromDraggingOutOfIt() {
        let tile = CGRect(x: 1450, y: 1024, width: 42, height: 46)
        let down = CGPoint(x: 1471, y: 1047), up = CGPoint(x: 1479, y: 1047)
        var gesture = ClickGesture(at: down)
        XCTAssertFalse(gesture.qualifies(at: up, modified: false))
        gesture.track(up, controlFrame: tile)
        XCTAssertTrue(gesture.qualifies(at: up, modified: false, controlFrame: tile))
        XCTAssertFalse(gesture.qualifies(at: up, modified: true, controlFrame: tile))
        gesture.track(CGPoint(x: tile.maxX + 2, y: up.y), controlFrame: tile)
        XCTAssertFalse(gesture.qualifies(at: down, modified: false, controlFrame: tile))
    }
}
