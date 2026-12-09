import AppKit
import XCTest
@testable import ScreenPair

final class NotificationBannerTests: XCTestCase {
    func testCardsUnderAnonymousContainersAreCollectedWithoutReadingTheirContent() {
        let containers = ["dialog": ["scroll", "controls"], "scroll": ["banner", "group"], "group": ["alert"]]
        let cards = NotificationBannerAX.cards(in: "dialog", kind: { node in
            switch node {
            case "banner", "alert": return .card
            case "controls": return .other
            default: return .container
            }
        }, children: { node in
            XCTAssertNotNil(containers[node], "Tried to read a card's contents or an unrelated control")
            return containers[node]
        })
        XCTAssertEqual(cards.map(Set.init), ["alert", "banner"])
    }

    func testIncompleteOrCyclicTreesAreNeverReportedAsADeliveryOrDismissal() {
        let partial = NotificationBannerAX.cards(in: 0, kind: { $0 == 2 ? .card : .container },
                                                children: { $0 == 0 ? [1, 2] : nil })
        XCTAssertNil(partial)
        XCTAssertNil(NotificationBannerAX.cards(in: 0, kind: { _ in .container }, children: { [$0] }))
        XCTAssertEqual(NotificationBannerAX.cards(in: 0, kind: { _ in .other }, children: { _ in [] }), [])
    }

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

    /// Send a neutral banner to each connected desktop and check its real hit region.
    /// With one desktop the system presents the banner and the router stays inactive.
    @MainActor func testNativeBannerAndHitRegionOnConnectedDisplays() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_TEST_NOTIFICATION"] == "1",
              DisplayTopology.sessionActive, AXIsProcessTrusted(), !DisplayTopology.screens.isEmpty else {
            throw XCTSkip("Opt in on an unlocked desktop with Accessibility")
        }
        if ProcessInfo.processInfo.environment["SCREENPAIR_TEST_SYSTEM_POINTER"] == "1" {
            let pointer = InteractionDisplay()
            try await checkBanner(on: XCTUnwrap(pointer.screen), pointer: pointer)
        } else {
            for screen in DisplayTopology.screens {
                let bounds = CGDisplayBounds(displayID(screen))
                try await checkBanner(on: screen, pointer: InteractionDisplay { CGPoint(x: bounds.midX, y: bounds.midY) })
            }
        }
    }

    @MainActor private func checkBanner(on screen: NSScreen, pointer: InteractionDisplay) async throws {
        let bounds = CGDisplayBounds(displayID(screen))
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
        XCTAssertEqual(pointer.screen.map(displayID), displayID(screen))
        let other = DisplayTopology.screens.first { displayID($0) != displayID(screen) } ?? screen
        let previous = CGDisplayBounds(displayID(other))
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                              mouseCursorPosition: CGPoint(x: previous.midX, y: previous.midY), mouseButton: .left))
            pointer.receive(type, event: event) // an older click, never posted to the desktop
        }
        let monitor = NotificationBanners { pointer.screen.map(displayID) }
        monitor.update(enabled: true, topology: DisplayTopology.read())
        defer { monitor.stop() }
        XCTAssertEqual(monitor.isMonitoring, DisplayTopology.read().isExtended)
        let sender = Process()
        sender.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        sender.arguments = ["-e", #"display notification "正在验证这块屏幕的通知位置。" with title "ScreenPair 通知测试""#]
        try sender.run()
        defer { if sender.isRunning { sender.terminate() } }
        var sawNewCard = false
        var sawOnScreen = false
        for _ in 0..<140 {
            try await Task.sleep(nanoseconds: 35_000_000)
            guard case let .stack(_, cards) = probe.surface(in: app) else { continue }
            for card in cards where !oldCards.contains(BannerCard(card)) {
                sawNewCard = true
                guard let frame = windowFrame(card), bounds.contains(frame),
                      bounds.maxX - frame.maxX < 80, frame.minY - bounds.minY < 190 else { continue }
                sawOnScreen = true
                var hit = hitElement(at: CGPoint(x: frame.midX, y: frame.midY))
                for _ in 0..<10 {
                    guard let element = hit else { break }
                    if element == card { return }
                    hit = elementAttribute(element, kAXParentAttribute)
                }
            }
        }
        XCTFail("\(screen.localizedName): new card appeared=\(sawNewCard), top right=\(sawOnScreen), hit did not reach the new card")
    }
}
