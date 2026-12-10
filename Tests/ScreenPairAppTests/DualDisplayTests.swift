import AppKit
import XCTest
import ScreenPairCore
@testable import ScreenPair

final class DualDisplayTests: XCTestCase {
    private struct FixtureWindow: Decodable { let display: UInt32; let window: UInt32 }
    private struct Fixture {
        let process: Process
        let windows: [FixtureWindow]
    }

    @MainActor private func startFixture(dockTile: Bool = false, requiresTwo: Bool = true, fullscreenWindow: Bool = false, sameScreen: Bool = false, programKey: String = "SCREENPAIR_FIXTURE") async throws -> Fixture {
        guard let program = ProcessInfo.processInfo.environment[programKey] else {
            throw XCTSkip("Run scripts/test-displays.sh to enable the native fixture")
        }
        if (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true {
            throw XCTSkip("The locked desktop cannot expose the fixture's AX windows or pixels")
        }
        guard !NSScreen.screens.isEmpty && (!requiresTwo || NSScreen.screens.count >= 2) else { throw XCTSkip("Two extended displays are required") }
        let metadata = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: metadata) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = [metadata.path]
        var environment = ProcessInfo.processInfo.environment
        if dockTile { environment["SCREENPAIR_DOCK_TILE"] = "1" }
        if fullscreenWindow { environment["SCREENPAIR_FIXTURE_FULLSCREEN_WINDOW"] = "1" }
        if sameScreen { environment["SCREENPAIR_FIXTURE_SAME_SCREEN"] = "1" }
        process.environment = environment
        try process.run()
        do {
            for _ in 0..<70 {
                if let contents = try? Data(contentsOf: metadata) {
                    let windows = try JSONDecoder().decode([FixtureWindow].self, from: contents)
                    if AXIsProcessTrusted() {
                        let app = applicationElement(process.processIdentifier)
                        let _: Bool = try await waitFor("the fixture has published all its AX windows") {
                            let elements = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
                            let names = Set(elements.compactMap { attribute($0, kAXTitleAttribute) as? String })
                            return windows.indices.allSatisfy { names.contains("ScreenPair test \($0)") } ? true : nil
                        }
                    }
                    return Fixture(process: process, windows: windows)
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw NSError(domain: "ScreenPairTests.FixtureTimeout", code: 1)
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    @MainActor func testActualWindowMoveAndUndo() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, AXIsProcessTrusted() else {
            throw XCTSkip("Opt-in test requires Accessibility permission")
        }
        let fixture = try await startFixture()
        defer { fixture.process.terminate() }
        let app = applicationElement(fixture.process.processIdentifier)
        let windows = try XCTUnwrap(attribute(app, kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first { attribute($0, kAXTitleAttribute) as? String == "ScreenPair test 0" })
        let before = try XCTUnwrap(windowFrame(window))
        let screens = NSScreen.screens
        let target = try XCTUnwrap(screens.first { displayID($0) == fixture.windows[1].display })
        let mover = WindowMover()
        mover.move(window, to: target)
        try await Task.sleep(nanoseconds: 150_000_000)
        let after = try XCTUnwrap(windowFrame(window))
        XCTAssertEqual(Display.containingMost(of: after, in: screens.map(displayInfo))?.id, displayInfo(target).id)
        XCTAssertTrue(mover.canUndo)
        mover.undo()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(near(try XCTUnwrap(windowFrame(window)), before))
    }

    @MainActor func testFinderHandoffDoesNotRecallAnUnrelatedExistingWindow() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, AXIsProcessTrusted() else {
            throw XCTSkip("Opt-in test requires Accessibility permission")
        }
        let fixture = try await startFixture(requiresTwo: false)
        defer { fixture.process.terminate() }
        let app = applicationElement(fixture.process.processIdentifier)
        let windows = try XCTUnwrap(attribute(app, kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first)
        let file = URL(fileURLWithPath: "/example-fixture.pdf")
        XCTAssertFalse(OpenTarget(bundle: "fixture", document: file, existing: windows, baselineKnown: true).accepts(window))
        XCTAssertFalse(OpenTarget(bundle: "fixture", document: file, existing: [], baselineKnown: false).accepts(window))
        XCTAssertTrue(OpenTarget(bundle: "fixture", document: file, existing: [], baselineKnown: true).accepts(window))
    }

    @MainActor func testDockRecallSurvivesALateReopenAndCanUndoDuringVerification() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("Accessibility permission required") }
        let fixture = try await startFixture()
        defer { fixture.process.terminate() }
        let app = applicationElement(fixture.process.processIdentifier)
        let window = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let peer = try XCTUnwrap(namedWindow("ScreenPair test 1", in: app))
        let before = try XCTUnwrap(windowFrame(window))
        let peerBefore = try XCTUnwrap(windowFrame(peer))
        let target = try XCTUnwrap(screenWithID(fixture.windows[1].display))
        let mover = WindowMover()
        XCTAssertTrue(mover.recall(window, to: target))
        let _: Bool = try await waitFor("first placement") {
            windowFrame(window).map { CGDisplayBounds(displayID(target)).contains($0) } == true ? true : nil
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(place(window, at: before))
        let _: Bool = try await waitFor("late reopen corrected") {
            windowFrame(window).map { CGDisplayBounds(displayID(target)).contains($0) } == true ? true : nil
        }
        mover.interruptRecalls()
        XCTAssertTrue(mover.canUndo)
        mover.undo()
        let _: Bool = try await waitFor("original window frame") {
            windowFrame(window).map { near($0, before) } == true ? true : nil
        }
        XCTAssertTrue(near(try XCTUnwrap(windowFrame(peer)), peerBefore))
        XCTAssertFalse(mover.canUndo)
    }

    @MainActor func testVisibleSiblingCannotStandInForTheRecalledWindow() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("Accessibility permission required") }
        let fixture = try await startFixture(dockTile: true, requiresTwo: false, sameScreen: true)
        defer { fixture.process.terminate() }
        let pid = fixture.process.processIdentifier
        let app = applicationElement(pid)
        let selected = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let sibling = try XCTUnwrap(namedWindow("ScreenPair test 1", in: app))
        let frame = try XCTUnwrap(windowFrame(selected))
        let id = try XCTUnwrap(serverWindowID(for: frame, pid: pid))
        XCTAssertEqual(id, fixture.windows[0].window)
        XCTAssertTrue(place(sibling, at: frame, panels: true))
        XCTAssertEqual(AXUIElementSetAttributeValue(selected, kAXMinimizedAttribute as CFString, kCFBooleanTrue), .success)
        let _: Bool = try await waitFor("the selected surface is hidden while its sibling is visible at the same position") {
            guard windowIsOnScreen(sibling, pid: pid, id: fixture.windows[1].window),
                  near(windowFrame(sibling) ?? .null, frame), !windowIsOnScreen(selected, pid: pid, id: id) else { return nil }
            return true
        }
    }

    @MainActor func testExplicitDockRecallKeepsNativeFullScreenAcrossDisplaysAndUndo() async throws {
        _ = NSApplication.shared
        guard ProcessInfo.processInfo.environment["SCREENPAIR_TEST_FULLSCREEN"] == "1",
              AXIsProcessTrusted(), NSScreen.screensHaveSeparateSpaces else {
            throw XCTSkip("Opt in to switching the native fixture's full-screen Space")
        }
        let previous = NSWorkspace.shared.frontmostApplication
        let fixture = try await startFixture(dockTile: true, fullscreenWindow: true)
        defer {
            fixture.process.terminate()
            if let previous, !previous.isTerminated { _ = previous.activate() }
        }
        let app = applicationElement(fixture.process.processIdentifier)
        let window = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let source = try XCTUnwrap(screenWithID(fixture.windows[0].display))
        let target = try XCTUnwrap(screenWithID(fixture.windows[1].display))
        _ = NSRunningApplication(processIdentifier: fixture.process.processIdentifier)?.activate()
        XCTAssertEqual(AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanTrue), .success)
        func full(on screen: NSScreen) -> Bool {
            guard attribute(window, "AXFullScreen") as? Bool == true, let frame = windowFrame(window) else { return false }
            let bounds = CGDisplayBounds(displayID(screen))
            // Native full-screen windows may stop below a laptop camera housing.
            return bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) && abs(frame.width - bounds.width) <= 2 &&
                frame.height >= bounds.height - screen.safeAreaInsets.top - 2
        }
        let _: Bool = try await waitFor("native full screen on source") { full(on: source) ? true : nil }
        try await Task.sleep(nanoseconds: 700_000_000)
        let mover = WindowMover()
        XCTAssertFalse(mover.move(window, to: target))
        XCTAssertTrue(mover.recall(window, to: source))
        XCTAssertTrue(full(on: source))
        XCTAssertFalse(mover.canUndo)
        XCTAssertTrue(mover.recall(window, to: target))
        // The transfer is already committed to this window. A subsequent unrelated click
        // must not send it back into its original full-screen Space.
        let following = WindowFollowing(mover: mover, excluded: { _ in true })
        following.newInput(at: ProcessInfo.processInfo.systemUptime)
        let _: Bool = try await waitFor("full screen on destination") { full(on: target) && mover.canUndo ? true : nil }
        mover.undo()
        let _: Bool = try await waitFor("full screen on original display") { full(on: source) ? true : nil }
    }

    @MainActor func testWindowCaptureOnEachPhysicalDisplay() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, CGPreflightScreenCaptureAccess() else {
            throw XCTSkip("Opt-in test requires screen recording permission")
        }
        let fixture = try await startFixture()
        defer { fixture.process.terminate() }
        XCTAssertEqual(Set(fixture.windows.map(\.display)), Set(DisplayTopology.screens.map(displayID)))
        for (index, item) in fixture.windows.enumerated() {
            let rows = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionIncludingWindow, item.window) as? [[String: Any]])
            let bounds = try XCTUnwrap(rows.first?[kCGWindowBounds as String] as? NSDictionary)
            let global = try XCTUnwrap(CGRect(dictionaryRepresentation: bounds))
            let display = CGDisplayBounds(item.display)
            let local = global.offsetBy(dx: -display.minX, dy: -display.minY)
            let image = try await capture(Target(id: item.display, area: local, window: item.window))
            let screen = try XCTUnwrap(NSScreen.screens.first { displayID($0) == item.display })
            XCTAssertEqual(image.width, Int((local.width * screen.backingScaleFactor).rounded()))
            XCTAssertEqual(image.height, Int((local.height * screen.backingScaleFactor).rounded()))
            let bitmap = NSBitmapImageRep(cgImage: image)
            let sample = try XCTUnwrap(bitmap.colorAt(x: image.width * 4 / 5, y: image.height / 2)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(sample.alphaComponent, 0.8)
            let components = [sample.redComponent, sample.greenComponent, sample.blueComponent]
            let dominant = index % components.count
            for channel in components.indices where channel != dominant {
                XCTAssertGreaterThan(components[dominant], components[channel] + 0.2)
            }
        }
    }
}

extension DualDisplayTests {
    @MainActor private func waitFor<T>(_ description: String, _ read: () -> T?) async throws -> T {
        for _ in 0..<70 {
            if let value = read() { return value }
            try await Task.sleep(nanoseconds: 70_000_000)
        }
        throw FixtureError.missing(description)
    }

    private enum FixtureError: Error { case missing(String) }

    private func namedWindow(_ name: String, in app: AXUIElement) -> AXUIElement? {
        let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.first { attribute($0, kAXTitleAttribute) as? String == name }
    }

    private func center(of display: CGDirectDisplayID) -> CGPoint {
        let frame = CGDisplayBounds(display)
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func click(on display: CGDirectDisplayID, pid: pid_t) -> DisplayClick {
        let bounds = CGDisplayBounds(display)
        return DisplayClick(display: display, point: CGPoint(x: bounds.midX, y: bounds.midY),
                            timestamp: ProcessInfo.processInfo.systemUptime, pid: pid, button: 0, count: 1, flags: [])
    }

    private func descendant(_ element: AXUIElement, depth: Int, matches: (AXUIElement) -> Bool) -> AXUIElement? {
        if matches(element) { return element }
        guard depth > 0 else { return nil }
        for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let found = descendant(child, depth: depth - 1, matches: matches) { return found }
        }
        return nil
    }

    @MainActor func testDockRestorationRoutesOnlyTheUnminimizedWindowBackToTheLaptop() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, AXIsProcessTrusted() else {
            throw XCTSkip("Opt-in test requires Accessibility permission")
        }
        let fixture = try await startFixture(dockTile: true, requiresTwo: false)
        defer { fixture.process.terminate() }
        let owner = try XCTUnwrap(NSRunningApplication(processIdentifier: fixture.process.processIdentifier))
        let app = applicationElement(owner.processIdentifier)
        let id = try XCTUnwrap(owner.bundleIdentifier)
        let target = fixture.windows[0].display
        let window = try XCTUnwrap(namedWindow("ScreenPair test 1", in: app))
        let sibling = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let siblingFrame = try XCTUnwrap(windowFrame(sibling))
        let mover = WindowMover()
        var handled = Set<AXUIElement>()
        mover.didPlace = { handled.insert($0) }
        let following = WindowFollowing(mover: mover, excluded: { $0 != id }, interaction: InteractionDisplay { self.center(of: target) })
        following.setMonitoring(true, applications: [owner])
        defer { following.setMonitoring(false) }
        XCTAssertEqual(AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue), .success)
        let dock = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first)
        let dockAX = applicationElement(dock.processIdentifier)
        var tile: AXUIElement?
        if !((UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "minimize-to-application")) ?? false) {
            tile = try await waitFor("fixture's minimized Dock item") {
                descendant(dockAX, depth: 3) {
                    attribute($0, kAXSubroleAttribute) as? String == kAXMinimizedWindowDockItemSubrole &&
                        (attribute($0, kAXTitleAttribute) as? String)?.contains("ScreenPair test 1") == true
                }
            }
            guard case .restore = tile.flatMap(dockDestination) else { return XCTFail("Wrong Dock role") }
        }
        // The real Dock tile supplies its role. Inject only a source display, never a desktop mouse event.
        _ = following.begin(click(on: target, pid: dock.processIdentifier), hit: tile)
        XCTAssertEqual(AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse), .success)
        following.finishClick()
        let _: Bool = try await waitFor("restored AX window on the clicked display") {
            guard handled.contains(window), let frame = windowFrame(window), CGDisplayBounds(target).contains(frame) else { return nil }
            return true
        }
        XCTAssertFalse(handled.contains(sibling))
        XCTAssertTrue(near(try XCTUnwrap(windowFrame(sibling)), siblingFrame))
    }

    @MainActor func testButtonOpensAMovablePanelOnItsSourceScreen() async throws {
        try await checkPanelFromCommand(.button)
    }

    @MainActor func testAppMenuWithoutAContainingWindowRoutesItsPanel() async throws {
        try await checkPanelFromCommand(.menu)
    }

    @MainActor func testAppCanHandleAWebLinkInItsOwnPlayer() async throws {
        try await checkPanelFromCommand(.link)
    }

    private enum PanelCommand { case button, menu, link }

    @MainActor private func checkPanelFromCommand(_ command: PanelCommand) async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, AXIsProcessTrusted() else {
            throw XCTSkip("Opt-in test requires Accessibility permission")
        }
        let fixture = try await startFixture(dockTile: command == .menu, requiresTwo: false)
        defer { fixture.process.terminate() }
        let owner = try XCTUnwrap(NSRunningApplication(processIdentifier: fixture.process.processIdentifier))
        let id = try XCTUnwrap(owner.bundleIdentifier)
        let app = applicationElement(owner.processIdentifier)
        let first = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let second = try XCTUnwrap(namedWindow("ScreenPair test 1", in: app))
        let original = try XCTUnwrap(windowFrame(second))
        let source = fixture.windows[0].display
        let control: AXUIElement
        var allowed = Set([id])
        if command == .menu {
            let menu = try XCTUnwrap(elementAttribute(app, kAXMenuBarAttribute))
            control = try XCTUnwrap(descendant(menu, depth: 5) {
                attribute($0, kAXRoleAttribute) as? String == kAXMenuItemRole &&
                attribute($0, kAXTitleAttribute) as? String == "Show test panel"
            })
        } else {
            control = try XCTUnwrap(descendant(first, depth: 4) {
                attribute($0, kAXRoleAttribute) as? String == (command == .link ? NSAccessibility.Role.link.rawValue : kAXButtonRole) &&
                attribute($0, kAXTitleAttribute) as? String == (command == .link ? "Play fixture video" : "Show test panel")
            })
            if command == .link {
                let browser = try XCTUnwrap(OpenTarget.from(hit: control, finder: false))
                XCTAssertTrue(browser.isWebLink)
                XCTAssertNotEqual(browser.bundle, id)
                allowed.insert(browser.bundle)
            }
        }
        let mover = WindowMover()
        var handled = Set<AXUIElement>()
        mover.didPlace = { handled.insert($0) }
        let following = WindowFollowing(mover: mover, excluded: { !allowed.contains($0) }, interaction: InteractionDisplay { self.center(of: source) })
        following.setMonitoring(true, applications: [owner])
        defer { following.setMonitoring(false) }
        XCTAssertEqual(following.begin(click(on: source, pid: owner.processIdentifier), hit: control), command == .menu)
        following.finishClick()
        XCTAssertEqual(AXUIElementPerformAction(control, kAXPressAction as CFString), .success)
        let panel = try await waitFor("new test panel") { namedWindow("ScreenPair fixture panel", in: app) }
        var writable = DarwinBoolean(false)
        _ = AXUIElementIsAttributeSettable(panel, kAXPositionAttribute as CFString, &writable)
        XCTAssertTrue(movable(panel, panels: true), "Fixture panel role \(String(describing: attribute(panel, kAXRoleAttribute))), subrole \(String(describing: attribute(panel, kAXSubroleAttribute))), writable \(writable.boolValue)")
        let _: Bool = try await waitFor("panel moved to command display") {
            guard handled.contains(panel), let frame = windowFrame(panel), CGDisplayBounds(source).contains(frame) else { return nil }
            return true
        }
        XCTAssertFalse(handled.contains(second))
        XCTAssertTrue(near(try XCTUnwrap(windowFrame(second)), original))
    }

    @MainActor func testInlineActionAndCancelledGestureLeaveExistingWindowsInPlace() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, AXIsProcessTrusted() else {
            throw XCTSkip("Opt-in test requires Accessibility permission")
        }
        let fixture = try await startFixture(requiresTwo: false)
        defer { fixture.process.terminate() }
        let pid = fixture.process.processIdentifier
        let owner = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let id = try XCTUnwrap(owner.bundleIdentifier)
        let app = applicationElement(pid)
        let first = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let mark = try XCTUnwrap(descendant(first, depth: 4) { attribute($0, kAXTitleAttribute) as? String == "Mark item" })
        let show = try XCTUnwrap(descendant(first, depth: 4) { attribute($0, kAXTitleAttribute) as? String == "Show test panel" })
        let mover = WindowMover()
        var placements = 0
        mover.didPlace = { _ in placements += 1 }
        let following = WindowFollowing(mover: mover, excluded: { $0 != id })
        following.setMonitoring(true, applications: [owner])
        defer { following.setMonitoring(false) }
        let origin = click(on: fixture.windows[0].display, pid: pid)
        _ = following.begin(origin, hit: mark)
        XCTAssertEqual(AXUIElementPerformAction(mark, kAXPressAction as CFString), .success)
        following.finishClick()
        let _: Bool = try await waitFor("inline action finished") {
            attribute(mark, kAXTitleAttribute) as? String == "Item marked" ? true : nil
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(placements, 0)
        _ = following.begin(click(on: origin.display, pid: pid), hit: show)
        following.cancel()
        following.finishClick()
        XCTAssertEqual(AXUIElementPerformAction(show, kAXPressAction as CFString), .success)
        _ = try await waitFor("panel after cancellation") { namedWindow("ScreenPair fixture panel", in: app) }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(placements, 0)
    }

    @MainActor func testPointerCrossingWithoutAClickSelectsTheOtherDesktop() throws {
        let ids = DisplayTopology.screens.map(displayID)
        guard ids.count > 1 else { throw XCTSkip("Two or more independent desktops required") }
        var location = CGPoint.zero
        let input = InteractionDisplay { location }
        for origin in ids {
            location = center(of: origin)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                input.receive(type, event: try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                                                mouseCursorPosition: location, mouseButton: .left)))
            }
            for destination in ids where destination != origin {
                location = center(of: destination)
                XCTAssertEqual(input.screen.map(displayID), destination)
                // A queued key event still uses the location it captured at key-down.
                XCTAssertEqual(input.screen(at: .infinity, eventPoint: center(of: origin)).map(displayID), origin)
            }
        }
        let beforeChange = input.screen.map(displayID)
        input.topologyChanged()
        XCTAssertNil(input.screen(at: 0, eventPoint: location))
        XCTAssertEqual(input.screen.map(displayID), beforeChange)
    }

    @MainActor func testKeyboardWindowOpensOnThePointerScreenWithoutAnArmedClick() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("The native fixture requires Accessibility") }
        let fixture = try await startFixture(dockTile: true)
        defer { fixture.process.terminate() }
        let owner = try XCTUnwrap(NSRunningApplication(processIdentifier: fixture.process.processIdentifier))
        let app = applicationElement(owner.processIdentifier)
        let main = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let sibling = try XCTUnwrap(namedWindow("ScreenPair test 1", in: app))
        let before = try XCTUnwrap(windowFrame(sibling))
        let trigger = try XCTUnwrap(descendant(main, depth: 4) { attribute($0, kAXTitleAttribute) as? String == "Run test shortcut" })
        var pointer = fixture.windows[0].display
        let target = CGDisplayBounds(pointer)
        let mover = WindowMover()
        var placed = Set<AXUIElement>()
        mover.didPlace = { placed.insert($0) }
        let monitor = WindowFollowing(mover: mover, excluded: { $0 != owner.bundleIdentifier },
                                      interaction: InteractionDisplay { self.center(of: pointer) })
        monitor.setMonitoring(true, applications: [owner])
        defer { monitor.setMonitoring(false) }
        // Only the fixture's own AppKit menu receives the key equivalent.
        XCTAssertEqual(AXUIElementPerformAction(trigger, kAXPressAction as CFString), .success)
        let panel: AXUIElement = try await waitFor("keyboard-created panel on the pointer display") {
            guard let window = namedWindow("ScreenPair fixture panel", in: app), placed.contains(window),
                  let frame = windowFrame(window), target.contains(frame) else { return nil }
            return window
        }
        pointer = fixture.windows[1].display
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(target.contains(try XCTUnwrap(windowFrame(panel))))
        XCTAssertTrue(near(before, try XCTUnwrap(windowFrame(sibling))))
    }

    @MainActor func testCompletedApplicationSwitchRecallsOnlyTheSelectedFixtureWindow() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("The native fixture requires Accessibility") }
        let fixture = try await startFixture(dockTile: true)
        defer { fixture.process.terminate() }
        let app = applicationElement(fixture.process.processIdentifier)
        let owner = try XCTUnwrap(NSRunningApplication(processIdentifier: fixture.process.processIdentifier))
        let selected = try XCTUnwrap(namedWindow("ScreenPair test 1", in: app))
        let other = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let before = try XCTUnwrap(windowFrame(selected))
        let untouched = try XCTUnwrap(windowFrame(other))
        let destination = fixture.windows[0].display
        let monitor = WindowFollowing(mover: WindowMover(), excluded: { $0 != owner.bundleIdentifier },
                                      interaction: InteractionDisplay { self.center(of: destination) },
                                      selectedWindow: { (owner, selected) })
        monitor.setMonitoring(true, applications: [owner])
        defer { monitor.setMonitoring(false) }
        monitor.switchedApplication(from: getpid(), at: ProcessInfo.processInfo.systemUptime)
        XCTAssertTrue(near(before, try XCTUnwrap(windowFrame(selected))))
        monitor.followAppSwitch = true
        monitor.switchedApplication(from: owner.processIdentifier, at: ProcessInfo.processInfo.systemUptime)
        XCTAssertTrue(near(before, try XCTUnwrap(windowFrame(selected))))
        monitor.switchedApplication(from: getpid(), at: ProcessInfo.processInfo.systemUptime)
        let _: Bool = try await waitFor("the selected window reaches the pointer screen") {
            windowFrame(selected).map { CGDisplayBounds(destination).contains($0) } == true ? true : nil
        }
        XCTAssertTrue(near(untouched, try XCTUnwrap(windowFrame(other))))
    }
}

extension DualDisplayTests {
    @MainActor func testTwoApplicationsCanCompleteTheirActionsInReverseOrder() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("The native fixture requires Accessibility") }
        let a = try await startFixture(requiresTwo: false)
        defer { a.process.terminate() }
        let b = try await startFixture(requiresTwo: false)
        defer { b.process.terminate() }
        let fixtures = [a, b]
        let owners = try fixtures.map { try XCTUnwrap(NSRunningApplication(processIdentifier: $0.process.processIdentifier)) }
        let bundle = try XCTUnwrap(owners.first?.bundleIdentifier)
        let mover = WindowMover()
        var placed = Set<AXUIElement>()
        mover.didPlace = { placed.insert($0) }
        var pointerDisplay = fixtures[0].windows[0].display
        let following = WindowFollowing(mover: mover, excluded: { $0 != bundle },
                                        interaction: InteractionDisplay { self.center(of: pointerDisplay) })
        following.setMonitoring(true, applications: owners)
        defer { following.setMonitoring(false) }
        var controls = [AXUIElement]()
        var siblings = [(AXUIElement, CGRect)]()
        for (i, fixture) in fixtures.enumerated() {
            let pid = fixture.process.processIdentifier
            let app = applicationElement(pid)
            let source = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
            let sibling = try XCTUnwrap(namedWindow("ScreenPair test 1", in: app))
            siblings.append((sibling, try XCTUnwrap(windowFrame(sibling))))
            let button = try XCTUnwrap(descendant(source, depth: 4) { attribute($0, kAXTitleAttribute) as? String == "Show test panel" })
            controls.append(button)
            pointerDisplay = fixture.windows[i].display
            _ = following.begin(click(on: pointerDisplay, pid: pid), hit: button)
            following.finishClick()
        }
        for i in [1, 0] {
            pointerDisplay = fixtures[i].windows[1 - i].display
            XCTAssertEqual(AXUIElementPerformAction(controls[i], kAXPressAction as CFString), .success)
            let app = applicationElement(fixtures[i].process.processIdentifier)
            let clickedDisplay = fixtures[i].windows[i].display
            let _: Bool = try await waitFor("delayed panel on its originating click's display") {
                guard let panel = namedWindow("ScreenPair fixture panel", in: app), placed.contains(panel),
                      let frame = windowFrame(panel), CGDisplayBounds(clickedDisplay).contains(frame) else { return nil }
                return true
            }
        }
        for (window, frame) in siblings {
            XCTAssertFalse(placed.contains(window))
            XCTAssertTrue(near(try XCTUnwrap(windowFrame(window)), frame))
        }
    }

    @MainActor func testKeyboardCommandKeepsItsScreenWhileAMenuResultIsDelayed() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("Accessibility permission required") }
        let fixture = try await startFixture(dockTile: true)
        defer { fixture.process.terminate() }
        let pid = fixture.process.processIdentifier
        let owner = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let app = applicationElement(pid)
        let main = try XCTUnwrap(namedWindow("ScreenPair test 0", in: app))
        let trigger = try XCTUnwrap(descendant(main, depth: 4) { attribute($0, kAXTitleAttribute) as? String == "Run test shortcut" })
        let target = fixture.windows[0].display
        var pointer = target
        let mover = WindowMover()
        var placed = Set<AXUIElement>()
        mover.didPlace = { placed.insert($0) }
        let following = WindowFollowing(mover: mover, excluded: { $0 != owner.bundleIdentifier },
                                        interaction: InteractionDisplay { self.center(of: pointer) })
        following.setMonitoring(true, applications: [owner])
        defer { following.setMonitoring(false) }
        following.command(in: pid, on: target, at: ProcessInfo.processInfo.systemUptime)
        pointer = fixture.windows[1].display
        XCTAssertEqual(AXUIElementPerformAction(trigger, kAXPressAction as CFString), .success)
        let _: Bool = try await waitFor("window stays with the keyboard command after the pointer crosses displays") {
            guard let panel = namedWindow("ScreenPair fixture panel", in: app), placed.contains(panel),
                  let frame = windowFrame(panel), CGDisplayBounds(target).contains(frame) else { return nil }
            return true
        }
        XCTAssertFalse(placed.contains(main))
    }

    @MainActor func testNewDialogFromAnUnobservedHelperFollowsItsSourceClick() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("Accessibility permission required") }
        let fixture = try await startFixture(dockTile: true)
        defer { fixture.process.terminate() }
        let helper = try await startFixture(programKey: "SCREENPAIR_DIALOG_FIXTURE")
        defer { helper.process.terminate() }
        let owner = try XCTUnwrap(NSRunningApplication(processIdentifier: fixture.process.processIdentifier))
        let helperOwner = try XCTUnwrap(NSRunningApplication(processIdentifier: helper.process.processIdentifier))
        let allowed = Set([owner.bundleIdentifier, helperOwner.bundleIdentifier].compactMap { $0 })
        let host = applicationElement(helperOwner.processIdentifier), origin = helper.windows[0].display
        let destination = helper.windows[1].display
        let ordinary = try XCTUnwrap(namedWindow("ScreenPair test 1", in: host))
        let ordinaryFrame = try XCTUnwrap(windowFrame(ordinary))
        let button = try XCTUnwrap(descendant(ordinary, depth: 4) { attribute($0, kAXTitleAttribute) as? String == "Open helper dialog" })
        XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
        let existing = try await waitFor("pre-existing helper dialog") { namedWindow("ScreenPair test dialog 1", in: host) }
        let existingFrame = try XCTUnwrap(windowFrame(existing))
        XCTAssertTrue(CGDisplayBounds(origin).contains(existingFrame))
        var pointer = destination
        let following = WindowFollowing(mover: WindowMover(), excluded: { !allowed.contains($0) },
                                        interaction: InteractionDisplay { self.center(of: pointer) })
        following.setMonitoring(true, applications: [owner])
        defer { following.setMonitoring(false) }
        let source = try XCTUnwrap(namedWindow("ScreenPair test 0", in: applicationElement(owner.processIdentifier)))
        _ = following.begin(click(on: destination, pid: owner.processIdentifier), hit: source)
        following.finishClick()
        pointer = origin
        XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
        let _: Bool = try await waitFor("new helper dialog visible on the click display") {
            guard let dialog = namedWindow("ScreenPair test dialog 2", in: host), let f = windowFrame(dialog),
                  CGDisplayBounds(destination).contains(f), windowIsOnScreen(dialog, pid: helperOwner.processIdentifier) else { return nil }
            return true
        }
        XCTAssertTrue(near(try XCTUnwrap(windowFrame(existing)), existingFrame))
        XCTAssertTrue(near(try XCTUnwrap(windowFrame(ordinary)), ordinaryFrame))
    }
}
