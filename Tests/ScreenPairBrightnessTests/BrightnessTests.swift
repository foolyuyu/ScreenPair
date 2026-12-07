import XCTest
@testable import ScreenPairBrightness

final class BrightnessTests: XCTestCase {
    let curve = BrightnessCurve(maximumHardware: 40, lowWhite: 0.55, highWhite: 0.80)

    func testPhysicalReferenceEndpointsAndEveryIntermediateStep() {
        XCTAssertEqual(curve.output(at: 0).hardware, 0)
        XCTAssertEqual(curve.output(at: 0).white, 0.55, accuracy: 0.000001)
        XCTAssertEqual(curve.output(at: 100).hardware, 40)
        XCTAssertEqual(curve.output(at: 100).white, 0.80, accuracy: 0.000001)
        XCTAssertEqual(curve.output(at: 50).hardware, 20)
        XCTAssertEqual(curve.output(at: 50).white, sqrt(0.55 * 0.80), accuracy: 0.000001)
        for n in 1...100 {
            let before = curve.output(at: n - 1), after = curve.output(at: n)
            XCTAssertGreaterThanOrEqual(after.hardware, before.hardware)
            XCTAssertGreaterThan(after.white, before.white)
            XCTAssertTrue((1...40).contains(after.hardware))
        }
        XCTAssertFalse(curve.isValid(for: 39))
    }

    func testPhysicalSweepFromZeroMaps40Through100OnceAndIgnoresWriteback() {
        var dial = PhysicalDial()
        XCTAssertEqual(dial.observe(40, expected: 0, level: 0, panelMaximum: 100, now: 0), .tracking(40))
        XCTAssertEqual(dial.observe(70, expected: 0, level: 0, panelMaximum: 100, now: 0.3), .tracking(70))
        XCTAssertEqual(dial.observe(100, expected: 0, level: 0, panelMaximum: 100, now: 0.7), .tracking(100))
        XCTAssertEqual(dial.observe(100, expected: 0, level: 0, panelMaximum: 100, now: 1.4), .apply(100))
        XCTAssertEqual(dial.observe(40, expected: 40, level: 100, panelMaximum: 100, now: 2), .idle)
        XCTAssertEqual(dial.observe(39, expected: 40, level: 100, panelMaximum: 100, now: 2.1), .tracking(97))
        XCTAssertEqual(dial.observe(0, expected: 40, level: 100, panelMaximum: 100, now: 2.2), .tracking(0))
        XCTAssertEqual(dial.observe(0, expected: 40, level: 100, panelMaximum: 100, now: 3), .apply(0))
    }

    func testPhysicalInputStartsAtCurrentMappedOutputAndCanBeCancelled() {
        var dial = PhysicalDial()
        XCTAssertEqual(dial.observe(60, expected: 20, level: 50, panelMaximum: 100, now: 0), .tracking(75))
        XCTAssertEqual(dial.observe(20, expected: 20, level: 50, panelMaximum: 100, now: 0.2), .idle)
        XCTAssertEqual(dial.observe(20, expected: 20, level: 50, panelMaximum: 100, now: 1.2), .idle)
        XCTAssertEqual(dial.observe(10, expected: 20, level: 50, panelMaximum: 100, now: 2), .tracking(25))
        XCTAssertEqual(dial.observe(10, expected: 20, level: 50, panelMaximum: 100, now: 3), .apply(25))
        XCTAssertEqual(dial.observe(101, expected: 10, level: 25, panelMaximum: 100, now: 4), .idle)
    }
}
