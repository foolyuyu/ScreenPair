import XCTest
import ScreenPairCore

final class ClickDisplayTests: XCTestCase {
    func testPointerMotionDoesNotRetargetASubsequentCommand() {
        var origin = ClickDisplayMemory()
        origin.remember(2)
        XCTAssertEqual(origin.target(available: [1, 2], pointer: 1), 2)
        origin.remember(1)
        XCTAssertEqual(origin.target(available: [1, 2], pointer: 2), 1)
    }
    func testCommandDuringMenuTrackingUsesTheMenuScreen() {
        var origin = ClickDisplayMemory()
        origin.remember(2)
        XCTAssertEqual(origin.target(available: [1, 2], tracking: 1, pointer: 2), 1)
    }
    func testColdStartDisconnectAndReattachDoNotInventAClick() {
        var origin = ClickDisplayMemory()
        XCTAssertEqual(origin.target(available: [1, 2], pointer: 2), 2)
        origin.remember(2)
        origin.reconcile([1])
        XCTAssertEqual(origin.target(available: [1], pointer: nil), 1)
        XCTAssertEqual(origin.target(available: [1, 2], pointer: 1), 1)
        XCTAssertNil(origin.target(available: [], pointer: 2))
    }
}

extension ClickDisplayTests {
    func testQueuedShortcutResolvesAgainstTheInputTimelineInBothDirections() {
        var history = ClickDisplayMemory()
        history.remember(1, at: 10)
        history.remember(2, at: 11)
        history.remember(1, at: 12)
        // A delayed menu callback may be delivered after the next real click.
        history.remember(2, at: 11.2)
        XCTAssertEqual(history.target(available: [1, 2], pointer: 2, at: 10.5), 1)
        XCTAssertEqual(history.target(available: [1, 2], pointer: 1, at: 11.5), 2)
        XCTAssertEqual(history.target(available: [1, 2], pointer: 2, at: 12.5), 1)
    }
}
