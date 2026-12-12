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
    func testSlowPanelDoesNotPlayBackRepeatsAfterTheKeyIsReleased() {
        var pacing = BrightnessKeyPacing()
        let up = Int(NX_KEYTYPE_BRIGHTNESS_UP) << 16
        pacing.completed(startedAt: 0.1, finishedAt: 0.43)
        for time in [0.14, 0.20, 0.30, 0.42] {
            XCTAssertFalse(pacing.accepts(repeated: BrightnessKeyRoute.isRepeat(up | 0x0a01), receivedAt: time))
            XCTAssertTrue(pacing.accepts(repeated: BrightnessKeyRoute.isRepeat(up | 0x0a00), receivedAt: time))
        }
        XCTAssertTrue(pacing.accepts(repeated: true, receivedAt: 0.44))
    }

    func testFastPanelStillPacesRepeatsAndAcceptsNewPressesImmediately() {
        var pacing = BrightnessKeyPacing()
        pacing.completed(startedAt: 1, finishedAt: 1.04)
        XCTAssertFalse(pacing.accepts(repeated: true, receivedAt: 1.06))
        XCTAssertTrue(pacing.accepts(repeated: false, receivedAt: 1.07))
        XCTAssertTrue(pacing.accepts(repeated: true, receivedAt: 1.13))
    }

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

final class BrightnessMappingTests: XCTestCase {
    private final class Panel: BrightnessDevice {
        enum Event: Equatable { case read, ddc(Int), gamma(Double), verify }
        let uuid = UUID()
        var target: BrightnessTarget? = .init(display: 7, profile: URL(fileURLWithPath: "/test.icc"))
        var hardware = 0
        var white = 1.0
        var events: [Event] = []
        var failWrite = false
        var disconnectAfterWrite = false
        var changeProfileAtFrame: Int?
        var dropNextWrite = false
        var frames = 0

        func maximum() -> Int { 100 }
        func read() -> Int { events.append(.read); return hardware }
        func write(_ value: Int, duringTransfer: () throws -> Void) throws {
            events.append(.ddc(value))
            if !failWrite && !dropNextWrite { hardware = value }
            dropNextWrite = false
            if disconnectAfterWrite { target = nil }
            try duringTransfer()
            if failWrite { throw DimmerError.message("DDC failed") }
        }
        func original(_ target: BrightnessTarget) -> ColorRamp { ColorRamp(channels: [[0, 1]]) }
        func capture(_ target: BrightnessTarget) -> ColorRamp { ColorRamp(channels: [[0, Float(white)]]) }
        func apply(_ ramp: ColorRamp, white: Double, to target: BrightnessTarget) {
            events.append(.gamma(white))
            self.white = white
            frames += 1
            if frames == changeProfileAtFrame {
                self.target = BrightnessTarget(display: target.display, profile: URL(fileURLWithPath: "/other.icc"))
            }
        }
        func matches(_ ramp: ColorRamp, white: Double, on target: BrightnessTarget) -> Bool {
            events.append(.verify)
            return abs(self.white - white) < 0.000001
        }
    }

    private let panel = Panel()
    private let curve = BrightnessCurve(maximumHardware: 40, lowWhite: 0.45, highWhite: 0.8)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func ready(at level: Int = 50, using custom: BrightnessCurve? = nil) throws -> DisplayMapping {
        let curve = custom ?? self.curve
        let config = Calibration(displayUUID: panel.uuid, displayName: "Mock", profilePath: "/test.icc",
                                 curve: curve, level: level)
        panel.hardware = curve.output(at: level).hardware
        panel.white = curve.output(at: level).white
        let state = DisplayMapping(device: panel, config: config, store: BrightnessStore(support: root), paused: false)
        _ = try state.poll()
        panel.events = []
        return state
    }

    private var gains: [Double] {
        panel.events.compactMap { if case .gamma(let value) = $0 { return value }; return nil }
    }

    private var writes: [Int] {
        panel.events.compactMap { if case .ddc(let value) = $0 { return value }; return nil }
    }

    func testHoldTraversesAllSixteenStepsBothWaysAndReadsOnlyWhenSettled() throws {
        let state = try ready(at: 0)
        let store = BrightnessStore(support: root)
        for direction in [BrightnessStep.up, .down] {
            panel.events = []
            let start = state.status.level
            var level = start
            for index in 0..<16 {
                XCTAssertTrue(state.step(direction, repeated: index > 0))
                XCTAssertFalse(state.step(direction, repeated: true))
                level = direction.next(from: level)
                XCTAssertGreaterThan(try state.poll(), 0)
                XCTAssertEqual(state.status.level, level)
                XCTAssertEqual(panel.hardware, curve.output(at: level).hardware)
                XCTAssertEqual(panel.white, curve.output(at: level).white, accuracy: 1e-8)
            }
            XCTAssertFalse(state.step(direction, repeated: true))
            XCTAssertEqual(level, direction == .up ? 100 : 0)
            XCTAssertEqual(writes.count, 16)
            XCTAssertEqual(writes, direction == .up ? writes.sorted() : writes.sorted(by: >))
            XCTAssertEqual(gains.count, 16 * 8)
            XCTAssertEqual(gains, direction == .up ? gains.sorted() : gains.sorted(by: >))
            let whites = [curve.output(at: start).white] + gains
            for (a, b) in zip(whites, whites.dropFirst()) { XCTAssertLessThan(abs(a - b), 0.005) }
            XCTAssertFalse(panel.events.contains(.read))
            XCTAssertEqual(state.config?.level, start)
            _ = try state.poll()
            XCTAssertEqual(panel.events.suffix(2), [.read, .verify])
            XCTAssertEqual(try store.load()[panel.uuid]?.level, level)
        }
    }

    func testRapidTapsCountIndividuallyWithoutSkippingIntermediateLevels() throws {
        let state = try ready(at: 25)
        for _ in 0..<4 { state.step(.up) }
        for level in [31, 38, 44, 50] {
            _ = try state.poll()
            XCTAssertEqual(state.status.level, level)
        }
        state.step(.down)
        _ = try state.poll()
        try state.finishKeyboardRun()
        XCTAssertEqual(writes, [12, 15, 18, 20, 18])
        XCTAssertEqual(state.config?.level, 44)
        XCTAssertEqual(panel.white, curve.output(at: 44).white, accuracy: 1e-8)
    }

    func testImmediateReversalUsesDisplayedLevelBeforeReadbackAndCancelsOppositeTaps() throws {
        let state = try ready(at: 19)
        state.step(.up)
        _ = try state.poll()
        XCTAssertEqual(state.status.level, 25)
        XCTAssertEqual(state.config?.level, 19)
        state.step(.down)
        XCTAssertFalse(state.step(.up, repeated: true))
        _ = try state.poll()
        XCTAssertEqual(state.status.level, 19)
        state.step(.up)
        state.step(.down)
        XCTAssertFalse(state.hasPendingStep)
        _ = try state.poll()
        XCTAssertEqual(writes, [10, 8])
        XCTAssertEqual(gains.count, 16)
        XCTAssertEqual(gains.prefix(8).sorted(), Array(gains.prefix(8)))
        XCTAssertEqual(gains.suffix(8).sorted(by: >), Array(gains.suffix(8)))
        XCTAssertEqual(panel.white, curve.output(at: 19).white)
        XCTAssertEqual(state.config?.level, 19)
    }

    func testLastWhiteIsCheckedWhenThePanelAlreadyConfirmsTheBacklight() throws {
        let state = try ready(at: 19)
        state.step(.up)
        _ = try state.poll()
        panel.white = 1
        panel.events = []
        _ = try state.poll()
        let target = curve.output(at: 25).white
        XCTAssertEqual(panel.events, [.read, .verify, .gamma(target), .verify])
        XCTAssertEqual(state.config?.level, 25)
        XCTAssertEqual(panel.white, target)
    }

    func testLateHardwareConfirmationRepairsOnlyTheFinalTarget() throws {
        let state = try ready()
        panel.dropNextWrite = true
        state.step(.up)
        _ = try state.poll()
        XCTAssertEqual(panel.hardware, 20)
        XCTAssertEqual(state.config?.level, 50)
        _ = try state.poll()
        XCTAssertEqual(writes, [22, 22])
        XCTAssertEqual(gains.count, 8)
        XCTAssertEqual(state.config?.level, 56)
        XCTAssertEqual(panel.hardware, 22)
    }

    func testReconnectRecognizesOnlyTheInterruptedWriteThatActuallyReachedThePanel() throws {
        let state = try ready()
        state.step(.up)
        _ = try state.poll()
        state.invalidate()
        _ = try state.poll()
        XCTAssertEqual(state.config?.level, 56)
        XCTAssertEqual(writes, [22])

        state.step(.up)
        _ = try state.poll()
        state.invalidate()
        panel.hardware = 22 // user changed the monitor during the disconnection
        _ = try state.poll()
        XCTAssertEqual(state.config?.level, 56)
        XCTAssertEqual(writes, [22, 25])
        XCTAssertEqual(panel.white, curve.output(at: 56).white)
    }

    func testWorkerDrainsSeparateTapsAndDiscardsBackloggedRepeats() throws {
        let state = try ready()
        let active = expectation(description: "worker connected")
        let confirmed = expectation(description: "last step confirmed")
        let controller = MappingController(state: state, uuid: panel.uuid) { status in
            if status.level == 50, status.available != nil { active.fulfill() }
            if status.calibration?.level == 63 { confirmed.fulfill() }
        }
        wait(for: [active], timeout: 2)
        controller.step(.up, repeated: false)
        for _ in 0..<12 { controller.step(.up, repeated: true) }
        controller.step(.up, repeated: false)
        wait(for: [confirmed], timeout: 3)
        controller.stop()
        XCTAssertEqual(writes, [22, 25])
        XCTAssertEqual(try BrightnessStore(support: root).load()[panel.uuid]?.level, 63)
    }

    func testPartialDimRetriesHardwareWithoutReplayingGammaOrTrackingTheDial() throws {
        let state = try ready()
        panel.failWrite = true
        state.step(.down)
        XCTAssertThrowsError(try state.poll())
        XCTAssertEqual(writes, [18])
        XCTAssertEqual(gains.last, curve.output(at: 44).white)
        XCTAssertEqual(state.status.level, 50)
        state.failedPoll()
        panel.events = []
        panel.failWrite = false
        _ = try state.poll()
        XCTAssertEqual(panel.events, [.read, .verify, .ddc(18), .read])
        XCTAssertEqual(state.status.level, 44)
        XCTAssertEqual(try BrightnessStore(support: root).load()[panel.uuid]?.level, 44)
    }

    func testDisconnectBetweenWritesBlocksGammaAndDoesNotCommit() throws {
        let state = try ready()
        panel.disconnectAfterWrite = true
        state.step(.up)
        XCTAssertThrowsError(try state.poll())
        XCTAssertEqual(panel.events, [.ddc(22)])
        XCTAssertEqual(state.status.level, 50)
    }

    func testProfileChangeDuringFadeStopsTheRemainingFrames() throws {
        let state = try ready()
        panel.changeProfileAtFrame = 3
        state.step(.down)
        XCTAssertThrowsError(try state.poll())
        state.failedPoll()
        _ = try state.poll()
        XCTAssertEqual(gains.count, 3)
        XCTAssertEqual(state.config?.level, 50)
        XCTAssertNil(state.status.available)
        XCTAssertFalse(state.step(.down))
    }

    func testSoftwareOnlyRangeUsesNoBacklightWrites() throws {
        let software = BrightnessCurve(maximumHardware: 0, lowWhite: 0.3, highWhite: 0.8)
        let state = try ready(using: software)
        state.step(.down)
        _ = try state.poll()
        _ = try state.poll()
        XCTAssertEqual(writes, [])
        XCTAssertEqual(gains.count, 8)
        XCTAssertEqual(panel.white, software.output(at: 44).white)
        XCTAssertEqual(state.status.level, 44)
    }

    func testConstantWhiteKeepsTheProfileUntouched() throws {
        let hardware = BrightnessCurve(maximumHardware: 40, lowWhite: 1, highWhite: 1)
        let state = try ready(using: hardware)
        state.step(.up)
        _ = try state.poll()
        _ = try state.poll()
        XCTAssertEqual(writes, [22])
        XCTAssertTrue(gains.isEmpty)
        XCTAssertEqual(state.status.level, 56)
    }

    func testCancellingAnUnconfiguredPreviewNeverReplaysAnEmptyRamp() throws {
        panel.white = 0
        let state = DisplayMapping(device: panel, config: nil, store: BrightnessStore(support: root), paused: false)
        _ = try state.begin()
        try state.preview(curve, level: 100)
        try state.cancel()
        XCTAssertEqual(panel.white, 1)
        XCTAssertFalse(gains.contains(0))
        XCTAssertEqual(panel.hardware, 0)
    }

    func testKeysPreviewUnsavedCurveWithoutChangingSavedLevelAndCancelRestoresBoth() throws {
        let state = try ready(at: 50)
        _ = try state.begin()
        let preview = BrightnessCurve(maximumHardware: 30, lowWhite: 0.4, highWhite: 0.7)
        try state.preview(preview, level: 100)
        panel.events = []
        XCTAssertTrue(state.step(.down))
        _ = try state.poll()
        XCTAssertEqual(state.status.level, 44)
        XCTAssertEqual(writes, [preview.output(at: 44).hardware])
        XCTAssertEqual(gains, gains.sorted(by: >))
        XCTAssertEqual(panel.white, preview.output(at: 44).white)
        _ = try state.poll()
        XCTAssertEqual(state.config?.level, 50)
        XCTAssertEqual(state.config?.curve, curve)
        XCTAssertNil(try BrightnessStore(support: root).load()[panel.uuid])
        try state.cancel()
        _ = try state.poll()
        XCTAssertEqual(state.status.level, 50)
        XCTAssertEqual(panel.hardware, curve.output(at: 50).hardware)
        XCTAssertEqual(panel.white, curve.output(at: 50).white, accuracy: 1e-6)
    }

    func testSavingPreviewIncludesPendingKeyStepsButClosingCannotReplayThem() throws {
        let state = try ready()
        _ = try state.begin()
        state.step(.up)
        state.step(.up)
        _ = try state.poll()
        try state.save(curve, name: "Mock")
        XCTAssertEqual(state.config?.level, 63)
        XCTAssertEqual(panel.hardware, curve.output(at: 63).hardware)
        _ = try state.begin()
        state.step(.down)
        _ = try state.poll()
        try state.cancel()
        _ = try state.poll()
        XCTAssertEqual(state.config?.level, 63)
        XCTAssertEqual(panel.hardware, curve.output(at: 63).hardware)
        XCTAssertEqual(panel.white, curve.output(at: 63).white, accuracy: 1e-6)
    }

    func testPreviewCanIsolateDDCAndGammaThenCancelRestoresBoth() throws {
        let state = try ready()
        _ = try state.begin()
        try state.preview(curve, level: 100)
        panel.events = []
        try state.preview(BrightnessCurve(maximumHardware: 30, lowWhite: 0.45, highWhite: 0.8), level: 100)
        XCTAssertEqual(panel.events, [.read, .ddc(30), .read])
        panel.events = []
        let lowered = BrightnessCurve(maximumHardware: 30, lowWhite: 0.45, highWhite: 0.7)
        try state.preview(lowered, level: 100)
        XCTAssertEqual(panel.events, [.read, .verify, .gamma(lowered.output(at: 100).white), .verify])
        try state.cancel()
        XCTAssertEqual(panel.hardware, 20)
        XCTAssertEqual(panel.white, curve.output(at: 50).white, accuracy: 0.000001)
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
