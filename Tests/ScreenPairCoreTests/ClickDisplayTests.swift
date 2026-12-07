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
