import AppKit

/// One user-initiated check at a time. The result stays on the screen where the menu was used.
@MainActor final class UpdatePanel: NSObject {
    private let service: UpdateService
    private let installed: URL
    private var origin: CGDirectDisplayID?
    private(set) var panel: NSAlert?
    private var available: UpdateRelease?
    private var task: Task<Void, Never>?

    init(service: UpdateService = UpdateService(), installed: URL = Bundle.main.bundleURL) {
        self.service = service
        self.installed = installed
    }

    func check(on screen: CGDirectDisplayID?) {
        if let panel, task != nil || available != nil {
            origin = screen
            position()
            panel.window.orderFrontRegardless()
            return
        }
        origin = screen
        show("正在检查更新…", "正在查询 ScreenPair 的最新正式版本。", cancel: "取消")
        task = Task {
            do {
                let current = try PreparedUpdate.version(at: installed)
                let release = try await service.latest()
                try Task.checkCancellation()
                task = nil
                if release.version < current {
                    show("本机版本较新", "已安装 \(current)，GitHub 上的最新正式版为 \(release.version)。")
                } else if release.version == current {
                    show("已是最新版本", "当前使用 ScreenPair \(current)。")
                } else if release.archive == nil || release.signature == nil {
                    show("发现新版本 \(release.version)", "签名安装包尚未发布，请稍后再试。")
                } else {
                    available = release
                    show("发现新版本 \(release.version)", "当前版本为 \(current)。安装完成后，ScreenPair 会自动重新打开。",
                         install: true, cancel: "稍后")
                }
            } catch {
                if !Task.isCancelled { task = nil; show("未能检查更新", error.localizedDescription) }
            }
        }
    }

    @objc private func install() {
        guard let available, task == nil else { return }
        self.available = nil
        show("正在准备更新…", "正在下载 ScreenPair \(available.version) 并核对签名。", cancel: "取消")
        task = Task {
            do {
                let prepared = try await service.prepare(available, for: installed)
                if Task.isCancelled { prepared.discard(); return }
                try prepared.install()
                NSApp.terminate(nil)
            } catch {
                if !Task.isCancelled { task = nil; show("未能安装更新", error.localizedDescription) }
            }
        }
    }

    private func show(_ title: String, _ detail: String, install: Bool = false, cancel: String = "好") {
        panel?.window.orderOut(nil)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if install {
            let primary = alert.addButton(withTitle: "下载并安装")
            primary.target = self
            primary.action = #selector(self.install)
        }
        let close = alert.addButton(withTitle: cancel)
        close.target = self
        close.action = #selector(dismiss)
        if cancel != "好" { close.keyEquivalent = "\u{1b}" }
        alert.layout()
        let window = alert.window
        window.level = .modalPanel
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel = alert
        position()
        window.orderFrontRegardless()
    }

    func position() {
        guard let window = panel?.window,
              let screen = origin.flatMap(screenWithID) ?? NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main else { return }
        let frame = screen.visibleFrame
        window.setFrameOrigin(CGPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
    }

    @objc func dismiss() {
        task?.cancel()
        task = nil
        available = nil
        panel?.window.orderOut(nil)
        panel = nil
        origin = nil
    }
}
