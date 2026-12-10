import XCTest
import ApplicationServices
@testable import ScreenPair

final class WindowActionTests: XCTestCase {
    private let original = AXUIElementCreateApplication(400)
    private let window = AXUIElementCreateApplication(401)
    private func source(_ pid: pid_t, handoff: Bool = true) -> WindowActions.Route {
        .action(.init(pid: pid, protected: [original], existing: [original], sheets: [], canHandOff: handoff, openTarget: nil))
    }

    func testDockIconCanClaimOnlyTheLatestCompletedClick() {
        let actions = WindowActions()
        let icon = actions.arm(.application("example"), display: 2, since: 1)
        let focus = WindowActions.Result(pid: 21, element: window, kind: .focus)
        XCTAssertNil(actions.recipient(for: focus, bundle: "example", front: 21, focused: true, at: 1.01))
        icon.released = 1.1
        XCTAssertTrue(actions.recipient(for: focus, bundle: "example", front: 21, focused: true, at: 1.2) === icon)
        actions.newInput(at: 2)
        XCTAssertNil(actions.recipient(for: focus, bundle: "example", front: 21, focused: true, at: 2.1))
    }

    func testDockHelpersMustBeInsideTheRunningApplicationBundle() {
        let root = URL(fileURLWithPath: "/Applications/Example.app", isDirectory: true)
        let helper = root.appendingPathComponent("Contents/Frameworks/Renderer.app")
        XCTAssertTrue(DockApplication.contains(helper: helper, in: root))
        for path in ["/Applications/Example Helper.app", "/Applications/Example.app/Contents-old/Renderer.app",
                     "/System/Library/Example.app", root.path] {
            XCTAssertFalse(DockApplication.contains(helper: URL(fileURLWithPath: path), in: root))
        }
    }

    func testInvisibleFocusProxyIsIneligibleForDockRecall() {
        let proxy = CGRect(x: 100, y: 100, width: 1, height: 1)
        XCTAssertFalse(DockApplication.hasUsableSurface(proxy, subrole: kAXUnknownSubrole))
        XCTAssertTrue(DockApplication.hasUsableSurface(CGRect(x: 0, y: 40, width: 1260, height: 724), subrole: kAXStandardWindowSubrole))
    }

    func testClickingANotificationCanOpenItsAppWithoutMovingNotificationCenterAsAnAppWindow() {
        let actions = WindowActions()
        let click = actions.arm(source(11), display: 2, since: 1)
        click.released = 1.1
        click.activated = 12
        let history = WindowActions.Result(pid: 11, element: original, kind: .created)
        XCTAssertNil(actions.recipient(for: history, bundle: NotificationBannerAX.bundleID, front: 11, focused: false, at: 1.2))
        let opened = WindowActions.Result(pid: 12, element: window, kind: .created)
        XCTAssertEqual(actions.recipient(for: opened, bundle: "app", front: 12, focused: false, at: 1.3)?.sourceDisplay, 2)
    }

    func testDelayedResultsRemainAttributableToTheirOwnCommands() {
        let actions = WindowActions()
        let a = actions.arm(source(11), display: 2, since: 1)
        a.released = 1.1
        let b = actions.arm(source(12), display: 1, since: 2)
        b.released = 2.1
        for (pid, display): (pid_t, UInt32) in [(12, 1), (11, 2)] {
            for kind: WindowActions.ResultKind in [.created, .sheet, .restored] {
                let result = WindowActions.Result(pid: pid, element: window, kind: kind)
                XCTAssertEqual(actions.recipient(for: result, bundle: "app", front: 12, focused: false, at: 6)?.sourceDisplay, display)
            }
        }
        let focus = WindowActions.Result(pid: 11, element: window, kind: .focus)
        XCTAssertNil(actions.recipient(for: focus, bundle: "app", front: 11, focused: true, at: 2.3))
        actions.prune(at: 16)
        let late = WindowActions.Result(pid: 12, element: window, kind: .created)
        XCTAssertNil(actions.recipient(for: late, bundle: "app", front: 12, focused: false, at: 20))
        XCTAssertNil(actions.recipient(for: late, bundle: "app", front: 11, focused: false, at: 20))
        actions.newInput(at: 21)
        actions.prune(at: 21)
        XCTAssertTrue(actions.records.isEmpty)
    }

    func testCreationCanBePlacedBeforeMouseUpAndAnUnrelatedFocusCannot() {
        let actions = WindowActions()
        let press = actions.arm(source(11), display: 2, since: 1)
        let created = WindowActions.Result(pid: 11, element: window, kind: .created)
        let focus = WindowActions.Result(pid: 11, element: window, kind: .focus)
        XCTAssertNil(actions.recipient(for: created, bundle: "", front: 11, focused: false, at: 0.9))
        XCTAssertTrue(actions.recipient(for: created, bundle: "", front: 12, focused: false, at: 1.01) === press)
        XCTAssertNil(actions.recipient(for: focus, bundle: "", front: 11, focused: true, at: 1.01))
        actions.cancelPress(at: 1)
        XCTAssertNil(actions.recipient(for: created, bundle: "", front: 11, focused: false, at: 1.05))
    }

    func testOpaqueHandoffRequiresActivationAndAStructuralResult() {
        let actions = WindowActions()
        actions.arm(source(21), display: 1, since: 1).released = 1.1
        let press = actions.arm(source(22), display: 2, since: 2)
        press.released = 2.1
        let created = WindowActions.Result(pid: 21, element: window, kind: .created)
        XCTAssertEqual(actions.recipient(for: created, bundle: "target", front: 22, focused: false, at: 2.2)?.sourceDisplay, 1)
        press.activated = 21
        XCTAssertEqual(actions.recipient(for: created, bundle: "target", front: 21, focused: false, at: 2.3)?.sourceDisplay, 2)
        let reused = WindowActions.Result(pid: 21, element: original, kind: .focus)
        XCTAssertNil(actions.recipient(for: reused, bundle: "target", front: 21, focused: true, at: 2.4))
        actions.newInput(at: 2.5)
        XCTAssertEqual(actions.recipient(for: created, bundle: "target", front: 21, focused: false, at: 2.6)?.sourceDisplay, 1)
    }

    func testLaterGestureInSameAppSupersedesAnUnidentifiableEarlierClick() {
        let actions = WindowActions()
        actions.arm(source(11), display: 1, since: 1).released = 1.1
        let newer = actions.arm(source(11), display: 2, since: 2)
        let result = WindowActions.Result(pid: 11, element: window, kind: .created)
        XCTAssertTrue(actions.recipient(for: result, bundle: "", front: 11, focused: false, at: 2.2) === newer)
        actions.cancel()
        XCTAssertNil(actions.recipient(for: result, bundle: "", front: 11, focused: false, at: 2.3))
    }

    func testReusedSiblingNeedsAnActualFocusChangeWhileTheClickedWindowStaysPut() {
        let actions = WindowActions()
        let source = WindowActions.Source(pid: 11, protected: [original, window], existing: [original, window],
            sheets: [], canHandOff: true, openTarget: nil, clickedWindow: original, wasFrontmost: true)
        actions.arm(.action(source), display: 2, since: 1).released = 1.1
        let poll = WindowActions.Result(pid: 11, element: window, kind: .focus)
        let notice = WindowActions.Result(pid: 11, element: window, kind: .focus, focusChanged: true)
        let clicked = WindowActions.Result(pid: 11, element: original, kind: .focus, focusChanged: true)
        XCTAssertNil(actions.recipient(for: poll, bundle: "", front: 11, focused: true, at: 1.2))
        XCTAssertEqual(actions.recipient(for: notice, bundle: "", front: 11, focused: true, at: 1.2)?.sourceDisplay, 2)
        XCTAssertNil(actions.recipient(for: clicked, bundle: "", front: 11, focused: true, at: 1.2))
    }

    func testExactRestorationSurvivesAnotherClickAndNeverMovesItsSibling() {
        let actions = WindowActions()
        actions.arm(.restore([window, original], exact: window), display: 2, since: 1).released = 1.1
        actions.newInput(at: 2)
        let right = WindowActions.Result(pid: 23, element: window, kind: .restored)
        let wrong = WindowActions.Result(pid: 23, element: original, kind: .restored)
        XCTAssertEqual(actions.recipient(for: right, bundle: "", front: nil, focused: false, at: 2.1)?.sourceDisplay, 2)
        XCTAssertNil(actions.recipient(for: wrong, bundle: "", front: nil, focused: false, at: 2.1))
    }
}

extension WindowActionTests {
    func testOnlyUnclaimedCreationAsksTheArchiveAndNeverMovesASheetParentOrExistingWindowOnFocus() {
        let following = WindowFollowing(mover: WindowMover())
        let window = AXUIElementCreateApplication(getpid())
        var asked = 0
        following.layoutPlacement = { _, _ in asked += 1; return true }
        for kind in [WindowActions.ResultKind.focus, .sheet, .restored] {
            XCTAssertFalse(following.offerToLayout(window, kind: kind, claimed: false, fallback: {}))
        }
        XCTAssertFalse(following.offerToLayout(window, kind: .created, claimed: true, fallback: {}))
        XCTAssertTrue(following.offerToLayout(window, kind: .created, claimed: false, fallback: {}))
        following.pendingLayout = { _ in true }
        XCTAssertTrue(following.offerToLayout(window, kind: .restored, claimed: false, fallback: {}))
        XCTAssertFalse(following.offerToLayout(window, kind: .restored, claimed: true, fallback: {}))
        XCTAssertEqual(asked, 1)
    }
}
