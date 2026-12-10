import ScreenPairCore
import XCTest
@testable import ScreenPair

final class LayoutGeometryTests: XCTestCase {
    @MainActor func testMoveAndResizeBurstUpdatesLastFrameBeforeUnplug() async {
        let updates = LayoutGeometryUpdates<Int, CGRect>()
        let a = Display(id: "a", frame: CGRect(x: 0, y: 0, width: 800, height: 600), usable: .zero)
        let b = Display(id: "b", frame: a.frame.offsetBy(dx: 800, dy: 0), usable: .zero)
        let original = CGRect(x: 810, y: 10, width: 200, height: 100)
        let moved = original.offsetBy(dx: 170, dy: 80)
        let resized = moved.insetBy(dx: -20, dy: -10)
        var memory = LayoutMemory<Int>()
        _ = memory.observe(displays: [a, b], windows: [1: WindowPlacement(frame: original, display: b)], settled: true)
        let recorded = expectation(description: "latest geometry")
        var writes: [CGRect] = []
        for frame in [original, moved, resized] {
            updates.receive(1, read: { frame }) { final in
                writes.append(final)
                memory.record(WindowPlacement(frame: final, display: b), for: 1)
                recorded.fulfill()
            }
        }
        await fulfillment(of: [recorded], timeout: 0.5)
        XCTAssertEqual(writes, [resized])
        _ = memory.observe(displays: [a], windows: [:], settled: false)
        let moves = memory.observe(displays: [a, b], windows: [1: WindowPlacement(frame: original, display: a)], settled: true)
        XCTAssertEqual(moves[1], resized)
    }

    @MainActor func testDisablingDuringAXReadDiscardsTheResultWithoutCancellingASibling() async {
        let updates = LayoutGeometryUpdates<Int, Int>()
        let started = expectation(description: "AX read started")
        let survivor = expectation(description: "sibling completed")
        let release = DispatchSemaphore(value: 0)
        var accepted: [Int] = []
        updates.receive(1, read: {
            started.fulfill()
            _ = release.wait(timeout: .now() + 2)
            return 1
        }, apply: { accepted.append($0) })
        await fulfillment(of: [started], timeout: 1)
        updates.cancel { $0 == 1 }
        release.signal()
        updates.receive(2, read: { 2 }, apply: { accepted.append($0); survivor.fulfill() })
        await fulfillment(of: [survivor], timeout: 1)
        XCTAssertEqual(accepted, [2])
    }
}
