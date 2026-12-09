import AppKit
import ScreenPairCore
import XCTest
@testable import ScreenPair

final class NotificationBannerTests: XCTestCase {
    func testNewDeliveryUsesTheClickAtArrivalEvenAfterPointerMotionOrALaterClick() {
        var clicks = ClickDisplayMemory()
        clicks.remember(2, at: 10)
        clicks.remember(1, at: 12)
        var stack = NotificationStack<String>()
        stack.update([])
        stack.update(["first"]) { clicks.target(available: [1, 2], pointer: 1, at: 11) }
        XCTAssertEqual(stack.destination, 2)
        // Dwell, redraws, hovering and a click elsewhere do not move a visible stack.
        XCTAssertFalse(stack.update(["first"]) { XCTFail("A redraw requested a new display"); return 1 })
        XCTAssertEqual(stack.destination, 2)
        XCTAssertTrue(stack.update(["first", "second"]) { clicks.target(available: [1, 2], pointer: 2, at: 15) })
        XCTAssertEqual(stack.destination, 1)
        XCTAssertFalse(stack.update(["first"]) { XCTFail("A dismissal requested a new display"); return 2 })
        XCTAssertEqual(stack.destination, 1)
        XCTAssertTrue(stack.update(["replacement"]) { 2 }) // same count, different card
        XCTAssertEqual(stack.destination, 2)
        stack.update([])
        XCTAssertNil(stack.destination)
    }

    func testStartupAndClosingHistorySeedOnlyTheVisibleCards() {
        var stack = NotificationStack<String>()
        XCTAssertFalse(stack.update(["already here"]) { XCTFail("Repositioned old notifications"); return 1 })
        XCTAssertNil(stack.destination)
        XCTAssertTrue(stack.update(["already here", "new alert"]) { 2 })
        stack.update(nil) // history panel is open
        XCTAssertNil(stack.destination)
        XCTAssertFalse(stack.update(["already here", "new alert"]) { XCTFail("Repositioned history"); return 1 })
        XCTAssertNil(stack.destination)
        stack.update([])
        XCTAssertTrue(stack.update(["next banner"]) { 1 })
    }

    func testHostCornerMatchesDisplaysAboveLeftAndOfDifferentWidths() {
        let host = CGSize(width: 1280, height: 832)
        for display in [CGRect(x: 1280, y: 0, width: 1920, height: 1080),
                        CGRect(x: -900, y: 40, width: 900, height: 700),
                        CGRect(x: 120, y: -1440, width: 2560, height: 1440)] {
            let origin = NotificationBannerAX.topRightOrigin(host: host, display: display)
            XCTAssertEqual(origin.x + host.width, display.maxX)
            XCTAssertEqual(origin.y, display.minY)
        }
    }

    @MainActor func testSingleMirroredAndDisabledDesktopsNeverAttach() {
        let monitor = NotificationBanners { _ in XCTFail("Asked for a destination on an inactive desktop"); return nil }
        let primary = DisplayTopology.Output(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                             scale: 1, available: true, mirrorOf: 0)
        let mirror = DisplayTopology.Output(id: 2, frame: primary.frame, scale: 1, available: true, mirrorOf: 1)
        let external = DisplayTopology.Output(id: 3, frame: primary.frame.offsetBy(dx: 800, dy: 0),
                                              scale: 1, available: true, mirrorOf: 0)
        for outputs in [[], [primary], [external], [primary, mirror]] {
            monitor.update(enabled: true, topology: DisplayTopology(outputs))
            XCTAssertFalse(monitor.isMonitoring)
        }
        monitor.update(enabled: false, topology: DisplayTopology([primary, external]))
        XCTAssertFalse(monitor.isMonitoring)
    }

    /// Opt in on an unlocked test desktop with Script Editor banners enabled. This sends
    /// one neutral notification and tests the real system hit region without clicking it.
    @MainActor func testNativeBannerAndHitRegionOnSecondaryDisplay() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_TEST_NOTIFICATION"] == "1",
              NotificationBanners.sessionActive, AXIsProcessTrusted(), DisplayTopology.read().isExtended else {
            throw XCTSkip("Opt in on an unlocked extended desktop with Accessibility")
        }
        let screens = DisplayTopology.screens
        let secondary = try XCTUnwrap(screens.first { displayID($0) != CGMainDisplayID() })
        let bounds = CGDisplayBounds(displayID(secondary))
        let process = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: NotificationBannerAX.bundleID).first)
        let app = applicationElement(process.processIdentifier)
        var probe = NotificationBannerAX()
        let oldCards: Set<BannerCard>
        switch probe.surface(in: app) {
        case .absent: oldCards = []
        case let .stack(_, cards): oldCards = Set(cards.map(BannerCard.init))
        default: throw XCTSkip("Close Notification Center history and check that its AX tree is available")
        }
        let history = InteractionDisplay()
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                              mouseCursorPosition: CGPoint(x: bounds.midX, y: bounds.midY), mouseButton: .left))
            history.receive(type, event: event) // process-local, never posted to the desktop
        }
        let monitor = NotificationBanners { history.screen(at: $0).map(displayID) }
        monitor.update(enabled: true, topology: DisplayTopology.read())
        defer { monitor.stop() }
        let sender = Process()
        sender.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        sender.arguments = ["-e", #"display notification "正在验证外接屏的原生通知位置。" with title "ScreenPair 通知测试""#]
        try sender.run()
        defer { if sender.isRunning { sender.terminate() } }
        var sawNewCard = false
        var sawOnScreen = false
        for _ in 0..<140 {
            try await Task.sleep(nanoseconds: 35_000_000)
            guard case let .stack(_, cards) = probe.surface(in: app) else { continue }
            for card in cards where !oldCards.contains(BannerCard(card)) {
                sawNewCard = true
                guard let frame = windowFrame(card), bounds.contains(frame) else { continue }
                sawOnScreen = true
                var hit = hitElement(at: CGPoint(x: frame.midX, y: frame.midY))
                for _ in 0..<10 {
                    guard let element = hit else { break }
                    if element == card { return }
                    hit = elementAttribute(element, kAXParentAttribute)
                }
            }
        }
        XCTFail("Real notification appeared: \(sawNewCard); card inside secondary display: \(sawOnScreen); hit did not resolve to the new card")
    }
}
