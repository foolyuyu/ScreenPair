import XCTest
@testable import ScreenPair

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

final class BrightnessKeyTests: XCTestCase {
    func testKeyboardStepsFollowASixteenStepGrid() {
        XCTAssertEqual(BrightnessStep.up.next(from: 0), 6)
        XCTAssertEqual(BrightnessStep.up.next(from: 37), 38)
        XCTAssertEqual(BrightnessStep.up.next(from: 38), 44)
        XCTAssertEqual(BrightnessStep.up.next(from: 44), 50)
        XCTAssertEqual(BrightnessStep.up.next(from: 47), 50)
        XCTAssertEqual(BrightnessStep.up.next(from: 100), 100)
        XCTAssertEqual(BrightnessStep.down.next(from: 100), 94)
        XCTAssertEqual(BrightnessStep.down.next(from: 47), 44)
        XCTAssertEqual(BrightnessStep.down.next(from: 3), 0)
        XCTAssertEqual(BrightnessStep.down.next(from: 0), 0)
        var level = 0
        for _ in 0..<16 { level = BrightnessStep.up.next(from: level) }
        XCTAssertEqual(level, 100)
    }

    private func status(display: CGDirectDisplayID, profile: String, stored: String? = nil) -> BrightnessStatus {
        let config = Calibration(displayUUID: UUID(), displayName: "外接屏", profilePath: stored ?? profile,
                                 curve: BrightnessCurve(maximumHardware: 40, lowWhite: 0.55, highWhite: 0.8), level: 50)
        return BrightnessStatus(calibration: config, level: 50,
                                available: BrightnessTarget(display: display, profile: URL(fileURLWithPath: profile)))
    }

    func testOnlyAConfiguredReadyExternalPointerDisplayTakesTheKey() {
        let ready = status(display: 2, profile: "/tmp/night.icc")
        let profile = URL(fileURLWithPath: "/tmp/night.icc")
        XCTAssertTrue(BrightnessKeyRoute.routes(to: 2, builtIn: false, status: ready, profile: profile))
        XCTAssertFalse(BrightnessKeyRoute.routes(to: 1, builtIn: true, status: ready, profile: profile))
        XCTAssertFalse(BrightnessKeyRoute.routes(to: 3, builtIn: false, status: ready, profile: profile))
        XCTAssertFalse(BrightnessKeyRoute.routes(to: 2, builtIn: false, status: nil, profile: profile))
        XCTAssertFalse(BrightnessKeyRoute.routes(to: 2, builtIn: false, status: ready, profile: URL(fileURLWithPath: "/tmp/day.icc")))
        let unready = BrightnessStatus(calibration: ready.calibration, level: 50, available: nil)
        XCTAssertFalse(BrightnessKeyRoute.routes(to: 2, builtIn: false, status: unready, profile: profile))
    }

    func testHandledKeyDownSwallowsItsKeyUpAndPassedKeysStayWithTheSystem() {
        var route = BrightnessKeyRoute()
        let up = Int(NX_KEYTYPE_BRIGHTNESS_UP) << 16
        XCTAssertTrue(route.consume(subtype: 8, data: up | 0x0a00) { _ in true })
        XCTAssertTrue(route.consume(subtype: 8, data: up | 0x0b00) { _ in true })
        XCTAssertFalse(route.consume(subtype: 8, data: up | 0x0a00) { _ in false })
        XCTAssertFalse(route.consume(subtype: 8, data: up | 0x0b00) { _ in true })
        XCTAssertFalse(route.consume(subtype: 7, data: up | 0x0a00) { _ in true })
        let volume = Int(NX_KEYTYPE_SOUND_UP) << 16
        XCTAssertFalse(route.consume(subtype: 8, data: volume | 0x0a00) { _ in true })
    }
}

final class BrightnessStoreTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testEachDisplayKeepsItsOwnMappingAndInvalidFilesAreIgnored() throws {
        let store = BrightnessStore(support: root)
        let a = Calibration(displayUUID: UUID(), displayName: "A", profilePath: "/tmp/a.icc",
                            curve: BrightnessCurve(maximumHardware: 40, lowWhite: 0.55, highWhite: 0.8), level: 44)
        let b = Calibration(displayUUID: UUID(), displayName: "B", profilePath: "/tmp/b.icc",
                            curve: BrightnessCurve(maximumHardware: 100, lowWhite: 1, highWhite: 1), level: 100)
        try store.save(a)
        try store.save(b)
        let folder = root.appendingPathComponent("ScreenPair/Brightness")
        try Data("{".utf8).write(to: folder.appendingPathComponent(UUID().uuidString + ".json"))
        let loaded = try store.load()
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[a.displayUUID], a)
        XCTAssertEqual(loaded[b.displayUUID], b)
    }

    func testLegacyCalibrationMigratesOnceWithItsLastLevel() throws {
        let legacy = root.appendingPathComponent("ScreenPairBrightness")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let uuid = UUID()
        try Data("""
        {"displayUUID":"\(uuid.uuidString)","displayName":"A8-P27","profilePath":"/tmp/night.icc",
         "curve":{"maximumHardware":40,"lowWhite":0.55,"highWhite":0.8}}
        """.utf8).write(to: legacy.appendingPathComponent("calibration.json"))
        let store = BrightnessStore(support: root)
        XCTAssertTrue(try store.migrateLegacy(level: 37))
        XCTAssertFalse(try store.migrateLegacy(level: 80))
        let migrated = try XCTUnwrap(try store.load()[uuid])
        XCTAssertEqual(migrated.level, 37)
        XCTAssertEqual(migrated.curve, BrightnessCurve(maximumHardware: 40, lowWhite: 0.55, highWhite: 0.8))
    }
}
