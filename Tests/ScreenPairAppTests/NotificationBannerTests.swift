import AppKit
import XCTest
@testable import ScreenPair

final class NotificationBannerTests: XCTestCase {
    func testNewDeliveryUsesThePointerAndVisibleCardsStayPutUntilTheNextDelivery() {
        var pointer: CGDirectDisplayID = 2
        var stack = NotificationStack<String>()
        stack.update([])
        stack.update(["first"]) { pointer }
        XCTAssertEqual(stack.destination, 2)
        pointer = 1
        XCTAssertFalse(stack.update(["first"]) { XCTFail("A redraw requested a new display"); return pointer })
        XCTAssertEqual(stack.destination, 2)
        XCTAssertTrue(stack.update(["first", "second"]) { pointer })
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
        let monitor = NotificationBanners { XCTFail("Asked for a destination on an inactive desktop"); return nil }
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
              DisplayTopology.sessionActive, AXIsProcessTrusted(), DisplayTopology.read().isExtended else {
            throw XCTSkip("Opt in on an unlocked extended desktop with Accessibility")
        }
        let screens = DisplayTopology.screens
        let secondary = try XCTUnwrap(screens.first { displayID($0) != CGMainDisplayID() })
        let bounds = CGDisplayBounds(displayID(secondary))
        let process = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: NotificationBannerAX.bundleID).first)
        let app = applicationElement(process.processIdentifier)
        var probe = NotificationBannerAX()
        var baseline: Set<BannerCard>?
        for _ in 0..<12 {
            switch probe.surface(in: app) {
            case .absent: baseline = []
            case let .stack(_, cards): baseline = Set(cards.map(BannerCard.init))
            case .history: throw XCTSkip("Close Notification Center history to test a transient banner")
            case .unknown: break
            }
            if baseline != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let oldCards = try XCTUnwrap(baseline, "Notification Center did not expose its initial display state")
        let useDevicePointer = ProcessInfo.processInfo.environment["SCREENPAIR_TEST_SYSTEM_POINTER"] == "1"
        let pointer = useDevicePointer ? InteractionDisplay() : InteractionDisplay { CGPoint(x: bounds.midX, y: bounds.midY) }
        guard pointer.screen.map(displayID) == displayID(secondary) else { throw XCTSkip("Place the pointer on the secondary display") }
        let primary = CGDisplayBounds(CGMainDisplayID())
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                              mouseCursorPosition: CGPoint(x: primary.midX, y: primary.midY), mouseButton: .left))
            pointer.receive(type, event: event) // an older click, never posted to the desktop
        }
        let monitor = NotificationBanners { pointer.screen.map(displayID) }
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
