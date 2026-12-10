import ScreenPairCore
import XCTest
@testable import ScreenPair

final class LayoutArchiveFileTests: XCTestCase {
    func testFlushRebuildsCorruptionRetriesAFailedWriteAndPrunesOnReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("layouts.json")
        // Simulate an unavailable directory, then let the next forced flush retry.
        try Data().write(to: dir)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = LayoutArchiveFile(url: url, now: now)
        let a = Display(id: "a", frame: .zero, usable: .zero)
        let b = Display(id: "b", frame: .zero, usable: .zero)
        let windows = [(WindowSignature(bundle: "app", title: "private"), WindowPlacement(frame: .zero, display: a))]
        store.record(windows, on: [a, b], at: now)
        store.flush()
        try FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: url)
        XCTAssertFalse(LayoutArchiveFile(url: url).archive.hasLayout(for: [a, b]))
        store.flush()
        XCTAssertEqual(LayoutArchiveFile(url: url, now: now).archive, store.archive)
        let expired = LayoutArchiveFile(url: url, now: now.addingTimeInterval(LayoutArchive.lifetime))
        expired.flush()
        XCTAssertFalse(LayoutArchive(data: try Data(contentsOf: url)).hasLayout(for: [a, b]))
        // Maintenance also runs on a single display and while recording is paused.
        store.pruneIfDue(at: now.addingTimeInterval(LayoutArchive.lifetime))
        XCTAssertFalse(store.archive.hasLayout(for: [a, b]))
    }
}
