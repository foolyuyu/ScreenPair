import AppKit
import XCTest
@testable import ScreenPair

final class PointerDisplayTests: XCTestCase {
    func testPointerSelectsOneAwakeDesktopUsingQuartzCoordinates() {
        func output(_ id: UInt32, _ frame: CGRect, available: Bool = true, mirrors: UInt32 = 0) -> DisplayTopology.Output {
            .init(id: id, frame: frame, scale: 2, available: available, mirrorOf: mirrors)
        }
        let primary = output(1, CGRect(x: 0, y: 0, width: 900, height: 700))
        let left = output(2, CGRect(x: -1200, y: -50, width: 1200, height: 900))
        let upper = output(3, CGRect(x: 80, y: -800, width: 1000, height: 800))
        let desktop = DisplayTopology([primary, left, upper, output(4, primary.frame, mirrors: 1)])
        XCTAssertEqual(desktop.display(at: CGPoint(x: -1, y: 0)), 2)
        XCTAssertEqual(desktop.display(at: .zero), 1)
        XCTAssertEqual(desktop.display(at: CGPoint(x: 850, y: -1)), 3)
        XCTAssertEqual(desktop.display(at: CGPoint(x: 850, y: 0)), 1)
        XCTAssertNil(desktop.display(at: CGPoint(x: 2000, y: 0)))
        let asleep = DisplayTopology([primary, output(2, left.frame, available: false)])
        XCTAssertNil(asleep.display(at: CGPoint(x: -1, y: 0)))
    }
}
