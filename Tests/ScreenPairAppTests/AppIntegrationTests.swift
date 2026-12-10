import AppKit
import ImageIO
import XCTest
@testable import ScreenPair
import ScreenPairCore

final class AppIntegrationTests: XCTestCase {
    func testVideoLinkCanOpenTheHostPlayerOrReuseTheBrowserItActivated() {
        let web = OpenTarget(bundle: "browser", document: URL(string: "https://example.invalid/video"), existing: [], baselineKnown: false)
        let host = WindowActions.Source(pid: 1, protected: [], existing: [], sheets: [], canHandOff: true, openTarget: web)
        let window = AXUIElementCreateApplication(1)
        let player = WindowActions.Result(pid: 1, element: window, kind: .created)
        XCTAssertTrue(host.accepts(player, bundle: "video-app", focused: false, front: 1, activated: nil, age: 0.2))
        let browser = WindowActions.Result(pid: 2, element: window, kind: .focus)
        XCTAssertTrue(host.accepts(browser, bundle: "browser", focused: true, front: 2, activated: 2, age: 0.3))
        XCTAssertFalse(host.accepts(browser, bundle: "browser", focused: true, front: 2, activated: nil, age: 0.3))
    }

    func testPlainClicksProtectTheOriginalWindowAndIgnoreUnrelatedActivations() {
        // These handles are used only for identity comparisons; no AX messages are sent.
        let original = AXUIElementCreateApplication(1)
        let sibling = AXUIElementCreateApplication(2)
        let click = WindowActions.Source(pid: 1, protected: [original], existing: [original, sibling],
                                           sheets: [], canHandOff: false, openTarget: nil)
        let same = WindowActions.Result(pid: 1, element: original, kind: .focus)
        let different = WindowActions.Result(pid: 1, element: sibling, kind: .focus)
        let unrelated = WindowActions.Result(pid: 2, element: sibling, kind: .created)
        XCTAssertFalse(click.accepts(same, bundle: "app", focused: true, front: 1, activated: nil, age: 0))
        XCTAssertFalse(click.accepts(different, bundle: "app", focused: false, front: 1, activated: nil, age: 0))
        XCTAssertFalse(click.accepts(unrelated, bundle: "other", focused: true, front: 2, activated: 2, age: 0.2))
        XCTAssertTrue(click.accepts(different, bundle: "app", focused: true, front: 1, activated: nil, age: 0.2))
        XCTAssertFalse(click.accepts(different, bundle: "app", focused: true, front: 1, activated: nil, age: 10))
    }

    @MainActor func testAttachedDisplaysUseTheWindowServerCoordinateSpace() throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("No WindowServer display on this runner") }
        let displays = NSScreen.screens.map(displayInfo)
        XCTAssertEqual(Set(displays.map(\.id)).count, displays.count)
        for screen in NSScreen.screens {
            let info = displayInfo(screen)
            XCTAssertEqual(info.frame, CGDisplayBounds(displayID(screen)))
            XCTAssertTrue(info.frame.contains(info.usable))
        }
    }
}
