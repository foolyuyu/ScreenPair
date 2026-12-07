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

    @MainActor private func startFixture() async throws -> Fixture {
        guard let program = ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] else {
            throw XCTSkip("Run scripts/test-displays.sh to exercise two attached displays")
        }
        guard NSScreen.screens.count >= 2 else { throw XCTSkip("Two extended displays are required") }
        let metadata = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: metadata) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = [metadata.path]
        try process.run()
        do {
            for _ in 0..<70 {
                if let contents = try? Data(contentsOf: metadata) {
                    return Fixture(process: process, windows: try JSONDecoder().decode([FixtureWindow].self, from: contents))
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
        let fixture = try await startFixture()
        defer { fixture.process.terminate() }
        let app = applicationElement(fixture.process.processIdentifier)
        let windows = try XCTUnwrap(attribute(app, kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first)
        let file = URL(fileURLWithPath: "/example-fixture.pdf")
        XCTAssertFalse(FinderHandoff(bundle: "fixture", document: file, existing: windows, baselineKnown: true).accepts(window))
        XCTAssertFalse(FinderHandoff(bundle: "fixture", document: file, existing: [], baselineKnown: false).accepts(window))
        XCTAssertTrue(FinderHandoff(bundle: "fixture", document: file, existing: [], baselineKnown: true).accepts(window))
    }

    @MainActor func testWindowCaptureOnEachPhysicalDisplay() async throws {
        guard ProcessInfo.processInfo.environment["SCREENPAIR_FIXTURE"] != nil, CGPreflightScreenCaptureAccess() else {
            throw XCTSkip("Opt-in test requires screen recording permission")
        }
        let fixture = try await startFixture()
        defer { fixture.process.terminate() }
        XCTAssertEqual(fixture.windows.count, 2)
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
            let sample = try XCTUnwrap(bitmap.colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(sample.alphaComponent, 0.8)
            if index == 0 { XCTAssertGreaterThan(sample.redComponent, sample.greenComponent + 0.2) }
            else { XCTAssertGreaterThan(sample.greenComponent, sample.redComponent + 0.2) }
        }
    }
}
