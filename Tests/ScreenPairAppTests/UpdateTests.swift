import AppKit
import XCTest
@testable import ScreenPair

private func releaseData(_ version: String, signed: Bool = true, base: String = "https://github.com/foolyuyu/ScreenPair",
                         prerelease: Bool = false) throws -> Data {
    let archive = "ScreenPair-\(version)-universal.zip"
    let assets = (signed ? [archive, archive + ".sig"] : [archive]).map {
        ["name": $0, "browser_download_url": "\(base)/releases/download/v\(version)/\($0)"]
    }
    return try JSONSerialization.data(withJSONObject: ["tag_name": "v" + version, "prerelease": prerelease,
                                                       "draft": false, "assets": assets])
}

private final class ReleaseProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let scenario = request.value(forHTTPHeaderField: "X-Update-Fixture") ?? "0.5.0"
        guard request.url?.absoluteString == "https://api.github.com/repos/foolyuyu/ScreenPair/releases/latest",
              scenario != "offline" else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: scenario == "limited" ? 403 : 200,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let data = try! releaseData(scenario == "incomplete" ? "0.6.0" : scenario, signed: scenario != "incomplete")
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class UpdateTests: XCTestCase {
    func testComparesNumericVersionsAndUsesOnlyStableAssetsInThisRepository() throws {
        XCTAssertGreaterThan(try XCTUnwrap(ReleaseVersion("0.10.0")), try XCTUnwrap(ReleaseVersion("0.9.99")))
        for invalid in ["", "1", "1.2.3-beta", "1.2.3.4", "01.2.3", "1.0.-1", "v1.2.3"] {
            XCTAssertNil(ReleaseVersion(invalid))
        }
        let good = try UpdateRelease(data: releaseData("0.6.0"))
        XCTAssertEqual(good.archive?.lastPathComponent, "ScreenPair-0.6.0-universal.zip")
        XCTAssertEqual(good.signature?.lastPathComponent, "ScreenPair-0.6.0-universal.zip.sig")
        XCTAssertNil(try UpdateRelease(data: releaseData("0.6.0", signed: false)).signature)
        let other = try UpdateRelease(data: releaseData("0.6.0", base: "https://example.com"))
        XCTAssertNil(other.archive)
        XCTAssertNil(other.signature)
        XCTAssertThrowsError(try UpdateRelease(data: releaseData("1.0.0", prerelease: true)))
    }

    @MainActor func testNativeMenuKeepsEveryActionUnderFiveTopLevelChoices() throws {
        _ = NSApplication.shared
        let menu = NSMenu(), controller = AppController()
        controller.menuNeedsUpdate(menu)
        let entries = menu.items.filter { !$0.isSeparatorItem && !$0.isSectionHeader }
        XCTAssertEqual(entries.map(\.title), ["窗口", "截图", "设置", "检查更新…", "退出 ScreenPair"])
        let windows = try XCTUnwrap(entries[0].submenu).items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(Array(windows.dropLast()), ["移到操作屏", "撤销上次移动"])
        XCTAssertTrue(["暂停窗口跟随", "恢复窗口跟随"].contains(windows.last ?? ""))
        XCTAssertEqual(entries[1].submenu?.items.map(\.title), ["截取整个操作屏", "截取选区或窗口…"])
        let settings = try XCTUnwrap(entries[2].submenu)
        XCTAssertEqual(settings.items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["窗口跟随规则", "排除应用", "通知跟随指针", "截图快捷键", "外接屏亮度", "权限", "登录时打开"])
        let brightness = try XCTUnwrap(settings.item(withTitle: "外接屏亮度")?.submenu)
        XCTAssertEqual(brightness.items.map(\.title), [BrightnessFeature.supported ? "设置映射…" : "需要 Apple Silicon"])
        XCTAssertEqual(brightness.items.first?.isEnabled, BrightnessFeature.supported)
        XCTAssertEqual(settings.item(withTitle: "窗口跟随规则")?.submenu?.items.count, 5)
        XCTAssertNotNil(settings.item(withTitle: "权限")?.submenu?.item(withTitle: "验证截屏权限"))
        XCTAssertTrue(entries[3].isEnabled)
    }

    @MainActor func testUpdateMenuShowsItsResultOnTheInitiatingScreen() async throws {
        _ = NSApplication.shared
        let screens = DisplayTopology.screens
        guard !screens.isEmpty else { throw XCTSkip("No available desktop") }
        let app = try appWithVersion("0.5.0")
        defer { try? FileManager.default.removeItem(at: app) }
        for screen in screens {
            let panel = updatePanel("0.5.0", installed: app)
            defer { panel.dismiss() }
            var pointer = CGDisplayBounds(displayID(screen)).origin
            pointer.x += 20
            pointer.y += 20
            let controller = AppController(interaction: InteractionDisplay(pointer: { pointer }), updates: panel)
            let menu = NSMenu()
            controller.menuNeedsUpdate(menu)
            controller.menuWillOpen(menu)
            pointer = CGDisplayBounds(displayID(screens.last(where: { $0 !== screen }) ?? screen)).origin
            menu.performActionForItem(at: menu.indexOfItem(withTitle: "检查更新…"))
            XCTAssertEqual(panel.panel?.window.screen.map(displayID), displayID(screen))
            let result = try await wait(panel, for: "已是最新版本")
            XCTAssertTrue(result.window.isVisible)
            XCTAssertEqual(result.window.screen.map(displayID), displayID(screen))
            XCTAssertTrue(screen.visibleFrame.contains(result.window.frame))
            result.buttons.last?.performClick(nil)
            XCTAssertNil(panel.panel)
        }
    }

    @MainActor func testNewerOlderUnpublishedAndOfflineChecksAndCancellation() async throws {
        _ = NSApplication.shared
        guard let screen = DisplayTopology.screens.first else { throw XCTSkip("No available desktop") }
        let app = try appWithVersion("0.5.0")
        defer { try? FileManager.default.removeItem(at: app) }
        for (scenario, title, buttons) in [
            ("0.4.0", "本机版本较新", ["好"]), ("0.6.0", "发现新版本 0.6.0", ["下载并安装", "稍后"]),
            ("incomplete", "发现新版本 0.6.0", ["好"]), ("offline", "未能检查更新", ["好"]), ("limited", "未能检查更新", ["好"])
        ] {
            let panel = updatePanel(scenario, installed: app)
            panel.check(on: displayID(screen))
            let progress = panel.panel
            panel.check(on: displayID(screen))
            XCTAssertTrue(progress === panel.panel)
            let result = try await wait(panel, for: title)
            XCTAssertEqual(result.buttons.map(\.title), buttons)
            result.buttons.last?.performClick(nil)
            XCTAssertNil(panel.panel)
        }
        let cancelled = updatePanel("0.6.0", installed: app)
        cancelled.check(on: displayID(screen))
        cancelled.panel?.buttons.last?.performClick(nil)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertNil(cancelled.panel)
    }

    private func appWithVersion(_ version: String) throws -> URL {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version],
                                                      format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    @MainActor private func updatePanel(_ scenario: String, installed: URL) -> UpdatePanel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        config.httpAdditionalHeaders = ["X-Update-Fixture": scenario]
        return UpdatePanel(service: UpdateService(session: URLSession(configuration: config)), installed: installed)
    }

    @MainActor private func wait(_ panel: UpdatePanel, for title: String) async throws -> NSAlert {
        for _ in 0..<100 {
            if let alert = panel.panel, alert.messageText == title { return alert }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw UpdateIssue("Expected \(title), got \(panel.panel?.messageText ?? "no panel")")
    }
}
