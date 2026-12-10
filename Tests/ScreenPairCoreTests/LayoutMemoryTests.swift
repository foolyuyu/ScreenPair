import CoreGraphics
import XCTest
@testable import ScreenPairCore

final class LayoutMemoryTests: XCTestCase {
    let a = Display(id: "internal", frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                    usable: CGRect(x: 0, y: 20, width: 1000, height: 760))
    let b = Display(id: "desk", frame: CGRect(x: 1000, y: 0, width: 1200, height: 900),
                    usable: CGRect(x: 1000, y: 20, width: 1200, height: 860))
    func placement(_ x: CGFloat, _ d: Display) -> WindowPlacement {
        WindowPlacement(frame: CGRect(x: x, y: 100, width: 400, height: 250), display: d)
    }

    func unplug() -> LayoutMemory<Int> {
        var memory = LayoutMemory<Int>()
        _ = memory.observe(displays: [a, b], windows: [1: placement(100, a), 2: placement(1200, b)], settled: true)
        _ = memory.observe(displays: [a], windows: [:], settled: false)
        return memory
    }

    func testBothDisplaysRestoredEvenAfterManualMovesWhileUnplugged() {
        var memory = unplug()
        let rearranged = [1: placement(250, a), 2: placement(350, a), 3: placement(400, a)]
        XCTAssertTrue(memory.observe(displays: [a], windows: rearranged, settled: true).isEmpty)
        XCTAssertTrue(memory.observe(displays: [b, a], windows: [:], settled: false).isEmpty)
        let moves = memory.observe(displays: [b, a], windows: rearranged, settled: true)
        XCTAssertEqual(moves, [1: placement(100, a).frame, 2: placement(1200, b).frame])
        memory.finish(1)
        memory.finish(2)
        XCTAssertTrue(memory.observe(displays: [a, b], windows: rearranged, settled: true).isEmpty)
    }

    func testDeferredHiddenAndMinimizedWindowsKeepTheirOwnIdentities() {
        var memory = unplug()
        let coincident = [1: placement(300, a), 2: placement(300, a)]
        let first = memory.observe(displays: [a, b], windows: coincident, settled: true, unavailable: [2])
        XCTAssertEqual(Set(first.keys), [1])
        memory.finish(1)
        XCTAssertEqual(memory.observe(displays: [a, b], windows: coincident, settled: true)[2], placement(1200, b).frame)
    }

    func testExplicitMoveDuringReconnectClaimsOnlyItsWindow() {
        var memory = unplug()
        _ = memory.observe(displays: [a, b], windows: [:], settled: false)
        memory.finish(2)
        let current = [1: placement(210, a), 2: placement(350, a)]
        XCTAssertEqual(memory.observe(displays: [a, b], windows: current, settled: true), [1: placement(100, a).frame])
    }

    func testDifferentMonitorDoesNotConsumeOriginalLayout() {
        var memory = unplug()
        let c = Display(id: "projector", frame: b.frame, usable: b.usable)
        let current = [2: placement(300, a)]
        XCTAssertTrue(memory.observe(displays: [a, c], windows: current, settled: true).isEmpty)
        _ = memory.observe(displays: [a], windows: current, settled: true)
        XCTAssertEqual(memory.observe(displays: [a, b], windows: current, settled: true)[2], placement(1200, b).frame)
    }

    func testSameMonitorAtDifferentScaleAndOrientationFitsCurrentArea() {
        var memory = unplug()
        let portrait = Display(id: b.id, frame: CGRect(x: -600, y: -300, width: 600, height: 1000),
                               usable: CGRect(x: -600, y: -270, width: 600, height: 950))
        let moves = memory.observe(displays: [a, portrait], windows: [2: placement(300, a)], settled: true)
        XCTAssertEqual(moves[2], portrait.fit(placement(1200, b).frame, from: b))
    }

    func testAlreadyRestoredNewAndTerminatedWindowsAreIgnored() {
        var memory = unplug()
        memory.forget { $0 == 2 }
        let windows = [1: placement(100, a), 2: placement(200, a), 3: placement(300, a)]
        XCTAssertTrue(memory.observe(displays: [a, b], windows: windows, settled: true).isEmpty)
    }

    func testPermissionOrDisplayTransitionDoesNotInventAnEmptyDesktop() {
        var memory = unplug()
        XCTAssertTrue(memory.observe(displays: [], windows: [:], settled: true).isEmpty)
        XCTAssertEqual(memory.observe(displays: [a, b], windows: [1: placement(300, a)], settled: true)[1], placement(100, a).frame)
    }
}

extension LayoutMemoryTests {
    func testStartupAndResumingOnlySeedExistingWindowsEvenWithAnArchive() {
        var memory = LayoutMemory<Int>()
        let archive = [1: placement(1300, b)]
        XCTAssertTrue(memory.observe(displays: [a, b], windows: [1: placement(100, a)], settled: true, archived: archive).isEmpty)
        XCTAssertFalse(memory.hasPendingMoves)
        _ = memory.observe(displays: [a], windows: [3: placement(200, a)], settled: true)
        XCTAssertFalse(memory.trackedWindows.contains(3))
    }

    func testReconnectRespectsClaimAndIdentityBeforeUsingArchiveForReopenedOrHiddenWindows() {
        var memory = unplug()
        _ = memory.observe(displays: [a, b], windows: [:], settled: false)
        memory.finish(2)
        memory.finish(3) // Reopened while unplugged and already claimed on the returning desktop.
        let disk = [1: placement(1600, b), 2: placement(1400, b), 3: placement(1500, b), 4: placement(1450, b)]
        let current = [1: placement(100, a), 2: placement(200, a), 3: placement(300, a), 4: placement(400, a)]
        XCTAssertTrue(memory.observe(displays: [a, b], windows: current, settled: true, unavailable: [4], archived: disk).isEmpty)
        XCTAssertEqual(memory.observe(displays: [a, b], windows: current, settled: true), [4: placement(1450, b).frame])
    }

    func testSlowReconnectEnumerationCannotOverrideIdentityOrNewerClaims() {
        var memory = unplug()
        let current = [1: placement(100, a), 2: placement(220, a), 3: placement(320, a)]
        _ = memory.observe(displays: [a, b], windows: current, settled: true, archiveComplete: false)
        memory.finish(2)
        memory.record(placement(350, a), for: 3)
        XCTAssertTrue(memory.awaitingArchive)
        let disk = [1: placement(1100, b), 2: placement(1300, b), 3: placement(1500, b)]
        XCTAssertEqual(memory.observe(displays: [a, b], windows: current, settled: true, archived: disk),
                       [3: placement(1500, b).frame])
        XCTAssertFalse(memory.awaitingArchive)
    }

    func testSecondDisconnectDuringRestoreKeepsTheOriginalTargets() {
        var memory = unplug()
        _ = memory.observe(displays: [a, b], windows: [:], settled: false)
        _ = memory.observe(displays: [a], windows: [:], settled: false)
        XCTAssertEqual(memory.observe(displays: [a, b], windows: [2: placement(100, a)], settled: true)[2], placement(1200, b).frame)
    }
}
