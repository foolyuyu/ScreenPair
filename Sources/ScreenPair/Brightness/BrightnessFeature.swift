import AppKit
import OSLog

struct BrightnessDisplay: Equatable {
    let uuid: UUID
    let name: String
    let id: CGDirectDisplayID
    let mirrored: Bool
    let profile: URL?
}

@MainActor final class BrightnessFeature: NSObject {
    static var supported: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    private let store = BrightnessStore(support: URL.applicationSupportDirectory)
    private let desktop = BrightnessDesktop()
    private let keys = BrightnessKeys()
    private let prefs = UserDefaults.standard
    private let pauseKey = "brightnessMappingPaused"
    private let log = Logger(subsystem: "io.github.foolyuyu.ScreenPair", category: "brightness")
    private var controllers: [UUID: MappingController] = [:]
    private var statuses: [UUID: BrightnessStatus] = [:]
    private var editor: BrightnessSettings?
    private var sleeping = false, screensAsleep = false, sessionInactive = false
    private var suspended: Bool { sleeping || screensAsleep || sessionInactive }
    private(set) var paused = false
    var levelChanged: ((Calibration, Int) -> Void)?

    var configured: [Calibration] {
        statuses.values.compactMap { status in
            guard var config = status.calibration else { return nil }
            config.level = status.level
            return config
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    func start(pointer: @escaping () -> NSScreen?) {
        guard Self.supported else { return }
        let legacy = prefs.persistentDomain(forName: "io.github.foolyuyu.ScreenPairBrightness")
        do {
            if try store.migrateLegacy(level: legacy?["level"] as? Int ?? 0),
               prefs.object(forKey: pauseKey) == nil { prefs.set(legacy?["paused"] as? Bool ?? false, forKey: pauseKey) }
        } catch { log.error("旧亮度映射迁移失败：\(error.localizedDescription, privacy: .public)") }
        paused = prefs.bool(forKey: pauseKey)
        do {
            for (uuid, config) in try store.load() {
                statuses[uuid] = BrightnessStatus(calibration: config, level: config.level, available: nil)
                _ = controller(for: uuid)
            }
        } catch { log.error("读取亮度映射失败：\(error.localizedDescription, privacy: .public)") }
        keys.adjust = { [weak self] step, repeated in
            guard let self, let screen = pointer() else { return false }
            return self.adjust(step, repeated: repeated, on: displayID(screen))
        }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(self, selector: #selector(environment(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(environment(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func refreshKeys(trusted: Bool) {
        keys.enable(Self.supported && trusted && !suspended && !paused && statuses.values.contains { $0.calibration != nil })
    }

    private func adjust(_ step: BrightnessStep, repeated: Bool, on id: CGDirectDisplayID) -> Bool {
        guard !paused, !suspended, let uuid = monitorUUID(id), let controller = controllers[uuid],
              CGDisplayIsInMirrorSet(id) == 0, CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0,
              BrightnessKeyRoute.routes(to: id, builtIn: CGDisplayIsBuiltin(id) != 0,
                                        status: statuses[uuid], profile: selectedProfile(id)) else { return false }
        controller.step(step, repeated: repeated)
        return true
    }

    private func controller(for uuid: UUID) -> MappingController {
        if let existing = controllers[uuid] { return existing }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/m1ddc")
        let device = BrightnessMonitor(ddc: DDC(binary: helper, display: uuid), desktop: desktop)
        let state = DisplayMapping(device: device, config: statuses[uuid]?.calibration, store: store, paused: paused)
        let worker = MappingController(state: state, uuid: uuid) { [weak self] status in
            guard let self else { return }
            let previous = self.statuses.updateValue(status, forKey: uuid)
            if let config = status.calibration {
                self.levelChanged?(config, status.level)
                if previous?.level != status.level { self.editor?.levelChanged(status.level, on: uuid) }
                if previous?.calibration == nil { self.refreshKeys(trusted: AXIsProcessTrusted()) }
            }
        }
        controllers[uuid] = worker
        return worker
    }

    private func displays() -> [BrightnessDisplay] {
        let screens = NSScreen.screens
        return externalDisplayIDs().compactMap { id in
            guard let uuid = monitorUUID(id) else { return nil }
            let name = screens.first { displayID($0) == id }?.localizedName ?? statuses[uuid]?.calibration?.displayName ?? "外接显示器 \(id)"
            return BrightnessDisplay(uuid: uuid, name: name, id: id, mirrored: CGDisplayIsInMirrorSet(id) != 0,
                                     profile: selectedProfile(id))
        }
    }

    func showSettings(on screen: NSScreen) {
        guard Self.supported else { return }
        let window = editor ?? BrightnessSettings(controller: controller(for:))
        editor = window
        window.didClose = { [weak self] in self?.editor = nil }
        window.show(on: screen, displays: displays(), preferred: monitorUUID(displayID(screen)))
    }

    func togglePause() {
        editor?.close()
        paused.toggle()
        prefs.set(paused, forKey: pauseKey)
        controllers.values.forEach { $0.environmentChanged(paused: paused) }
        refreshKeys(trusted: AXIsProcessTrusted())
    }

    @objc private func environment(_ note: Notification) {
        let wasSuspended = suspended
        switch note.name {
        case NSWorkspace.willSleepNotification: sleeping = true
        case NSWorkspace.didWakeNotification: sleeping = false
        case NSWorkspace.screensDidSleepNotification: screensAsleep = true
        case NSWorkspace.screensDidWakeNotification: screensAsleep = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        default: break
        }
        desktop.setSuspended(suspended)
        if suspended { editor?.close() }
        else if let editor { editor.update(displays: displays(), preferred: editor.selection) }
        if wasSuspended != suspended {
            controllers.values.forEach { $0.environmentChanged(paused: paused) }
            refreshKeys(trusted: AXIsProcessTrusted())
        }
    }

    func stop() {
        keys.enable(false)
        editor?.close()
        controllers.values.forEach { $0.stop() }
        controllers.removeAll()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }
}
