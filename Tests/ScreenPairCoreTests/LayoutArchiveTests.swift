import CoreGraphics
import XCTest
@testable import ScreenPairCore

final class LayoutArchiveTests: XCTestCase {
    let a = Display(id: "internal", frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                    usable: CGRect(x: 0, y: 20, width: 1000, height: 760))
    let b = Display(id: "desk", frame: CGRect(x: 1000, y: 0, width: 1200, height: 900),
                    usable: CGRect(x: 1000, y: 20, width: 1200, height: 860))
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ x: CGFloat, _ d: Display) -> WindowPlacement {
        WindowPlacement(frame: CGRect(x: x, y: 100, width: 400, height: 250), display: d)
    }
    func sig(_ bundle: String, _ title: String?) -> WindowSignature { WindowSignature(bundle: bundle, title: title) }

    private func saved() -> LayoutArchive {
        var archive = LayoutArchive()
        archive.record([(sig("mail", "Inbox"), at(1200, b)), (sig("mail", "Draft"), at(100, a)),
                        (sig("notes", "Notes"), at(1500, b))], on: [a, b], at: start)
        return archive
    }

    func testTitlesAreStoredOnlyAsDigests() throws {
        let text = String(decoding: try saved().encoded(), as: UTF8.self)
        XCTAssertFalse(text.contains("Inbox"))
        XCTAssertTrue(text.contains(sig("mail", "Inbox").title))
        XCTAssertEqual(sig("x", "Inbox").title.count, 64)
    }

    func testRestartMatchesByTitleDigestAndSurvivesEncoding() throws {
        let archive = LayoutArchive(data: try saved().encoded())
        XCTAssertEqual(archive, saved())
        let places = archive.places(for: [1: sig("mail", "Draft"), 2: sig("mail", "Inbox")], on: [b, a], at: start)
        XCTAssertEqual(places, [1: at(100, a).frame, 2: at(1200, b).frame])
    }

    func testAmbiguousTitlesAndUnknownWindowsStayPut() {
        var archive = saved()
        XCTAssertTrue(archive.places(for: [1: sig("mail", "Inbox"), 2: sig("mail", "Inbox")], on: [a, b], at: start).isEmpty)
        XCTAssertTrue(archive.places(for: [1: sig("mail", "New Message"), 2: sig("mail", "Inbox")], on: [a, b], at: start)[1] == nil)
        archive.record([(sig("term", "zsh"), at(1100, b)), (sig("term", "zsh"), at(1300, b))], on: [a, b], at: start)
        XCTAssertTrue(archive.places(for: [1: sig("term", "zsh")], on: [a, b], at: start).isEmpty)
    }

    func testASingleWindowWhoseTitleChangedStillMatchesItsAppsSingleRecord() {
        let places = saved().places(for: [7: sig("notes", "Shopping")], on: [a, b], at: start)
        XCTAssertEqual(places[7], at(1500, b).frame)
        XCTAssertTrue(saved().places(for: [7: sig("notes", "A"), 8: sig("notes", "B")], on: [a, b], at: start).isEmpty)
    }

    func testAppsNotRunningAreIgnoredAndOnlyTheSameDisplaySetIsUsed() {
        let archive = saved()
        XCTAssertTrue(archive.places(for: [1: sig("music", "Library")], on: [a, b], at: start).isEmpty)
        let projector = Display(id: "projector", frame: b.frame, usable: b.usable)
        XCTAssertFalse(archive.hasLayout(for: [a, projector]))
        XCTAssertTrue(archive.places(for: [1: sig("mail", "Inbox")], on: [a, projector], at: start).isEmpty)
        XCTAssertTrue(archive.places(for: [1: sig("mail", "Inbox")], on: [a], at: start).isEmpty)
    }

    func testClosedAppsKeepTheirLayoutUntilThirtyDaysPass() {
        var archive = saved()
        archive.record([(sig("mail", "Inbox"), at(1300, b))], on: [a, b], at: start.addingTimeInterval(3600))
        XCTAssertEqual(archive.places(for: [1: sig("notes", "Notes")], on: [a, b], at: start)[1], at(1500, b).frame)
        XCTAssertEqual(archive.places(for: [1: sig("mail", "Draft"), 2: sig("mail", "Other")], on: [a, b], at: start)[1], at(100, a).frame)
        archive.prune(at: start.addingTimeInterval(LayoutArchive.lifetime + 1))
        XCTAssertTrue(archive.hasLayout(for: [a, b]))
        archive.prune(at: start.addingTimeInterval(LayoutArchive.lifetime + 3601))
        XCTAssertFalse(archive.hasLayout(for: [a, b]))
    }

    func testUnchangedLayoutDoesNotRequestAWrite() {
        var archive = saved()
        XCTAssertFalse(archive.record([(sig("mail", "Inbox"), at(1200, b)), (sig("mail", "Draft"), at(100, a))],
                                      on: [a, b], at: start.addingTimeInterval(60)))
        XCTAssertTrue(archive.record([(sig("mail", "Inbox"), at(1250, b))], on: [a, b], at: start.addingTimeInterval(120)))
    }

    func testIdleWindowKeepsThirtyDaysFromItsActualLastObservation() {
        var archive = saved()
        let lastSeen = start.addingTimeInterval(23 * 3600)
        XCTAssertFalse(archive.record([(sig("notes", "Notes"), at(1500, b))], on: [a, b], at: lastSeen))
        archive.prune(at: start.addingTimeInterval(LayoutArchive.lifetime))
        XCTAssertEqual(archive.matches(for: [1: sig("notes", "Notes")], on: [a, b],
                                       at: start.addingTimeInterval(LayoutArchive.lifetime))[1]?.seen, lastSeen)
        archive.prune(at: lastSeen.addingTimeInterval(LayoutArchive.lifetime))
        XCTAssertFalse(archive.hasLayout(for: [a, b]))
    }

    func testExpiredRecordsCannotPlaceBeforeTheFirstSample() {
        let expired = start.addingTimeInterval(LayoutArchive.lifetime)
        XCTAssertTrue(saved().matches(for: [1: sig("notes", "Notes")], on: [a, b], at: expired).isEmpty)
        var archive = saved()
        XCTAssertTrue(archive.prune(at: expired))
        XCTAssertFalse(archive.prune(at: expired))
    }

    func testOrdinalOnlyBreaksASingletonTitleMissAndSurvivesLegacyDecoding() throws {
        var archive = LayoutArchive()
        let original = WindowSignature(bundle: "docs", title: "first", ordinal: 2)
        archive.record([(original, at(1200, b))], on: [a, b], at: start)
        XCTAssertNil(archive.matches(for: [1: sig("docs", "renamed")], on: [a, b], at: start)[1])
        let moved = WindowSignature(bundle: "docs", title: "first", ordinal: 0)
        XCTAssertEqual(archive.matches(for: [1: moved], on: [a, b], at: start)[1]?.signature.ordinal, 2)
        let json = String(decoding: try archive.encoded(), as: UTF8.self).replacingOccurrences(of: #""ordinal":2,"#, with: "")
        let oldArchive = LayoutArchive(data: Data(json.utf8))
        XCTAssertNotNil(oldArchive.matches(for: [1: sig("docs", "renamed")], on: [a, b], at: start)[1])
    }

    func testMissingAXTitleCanOnlyUseASingletonRecord() {
        let unnamed = sig("docs", nil)
        var archive = LayoutArchive()
        archive.record([(unnamed, at(1100, b)), (sig("docs", "Notes"), at(120, a))], on: [a, b], at: start)
        XCTAssertNil(archive.matches(for: [1: unnamed], on: [a, b], at: start)[1])
        var single = LayoutArchive()
        single.record([(unnamed, at(1100, b))], on: [a, b], at: start)
        XCTAssertEqual(single.matches(for: [1: unnamed], on: [a, b], at: start)[1]?.frame, at(1100, b).frame)
    }

    func testPartialObservationAndRenamePreserveAbsentSibling() {
        var archive = saved()
        let newName = sig("mail", "Sent")
        archive.record([(newName, at(1320, b))], on: [a, b], at: start, replacing: [sig("mail", "Inbox")])
        let current = [1: newName, 2: sig("mail", "Draft"), 3: sig("mail", "Inbox")]
        let matches = archive.matches(for: current, on: [a, b], at: start)
        XCTAssertEqual(matches[1]?.frame, at(1320, b).frame)
        XCTAssertEqual(matches[2]?.frame, at(100, a).frame)
        XCTAssertNil(matches[3])
        XCTAssertFalse(archive.record([(newName, at(200, a))], on: [a], at: start))
    }

    func testCorruptOrMissingFileStartsEmpty() {
        XCTAssertEqual(LayoutArchive(data: Data("{".utf8)), LayoutArchive())
        XCTAssertEqual(LayoutArchive(data: nil), LayoutArchive())
        XCTAssertEqual(LayoutArchive(data: Data(#"{"version":2,"desktops":{}}"#.utf8)), LayoutArchive())
    }

    func testRestoredFrameFollowsTheSameMonitorAtANewPosition() {
        let moved = Display(id: b.id, frame: b.frame.offsetBy(dx: -2200, dy: 0), usable: b.usable.offsetBy(dx: -2200, dy: 0))
        XCTAssertEqual(saved().places(for: [1: sig("notes", "Notes")], on: [a, moved], at: start)[1], at(1500, b).frame.offsetBy(dx: -2200, dy: 0))
    }
}

extension LayoutArchiveTests {
    func testFirstSampleOfAReopenedWindowCannotSupplyItsOwnRestoreTarget() {
        var archive = saved()
        let original = archive.baseline(for: "notes", on: [a, b])
        let unknown = archive.baseline(for: "other", on: [a, b])
        archive.record([(sig("notes", "Notes"), at(220, a)), (sig("other", "first"), at(180, a))], on: [a, b], at: start)
        XCTAssertEqual(original.places(for: [1: sig("notes", "Notes")], on: [a, b], at: start)[1], at(1500, b).frame)
        XCTAssertFalse(unknown.hasLayout(for: [a, b]))
    }
}
