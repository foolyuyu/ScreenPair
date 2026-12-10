import AppKit
import OSLog

struct BrightnessStatus: Equatable {
    let level: Int
    let detail: String
    let available: Bool
    let paused: Bool
}

final class MappingController {
    private let config: Calibration
    private let ramp: ColorRamp
    private let ddc: DDC
    private let queue = DispatchQueue(label: "ScreenPairBrightness.monitor", qos: .utility)
    private let timer: DispatchSourceTimer
    private let prefs = UserDefaults.standard
    private let changed: (BrightnessStatus) -> Void
    private let logger = Logger(subsystem: "io.github.foolyuyu.ScreenPairBrightness", category: "mapping")
    private var level: Int
    private var paused: Bool
    private var suspended = false
    private var currentDisplay: CGDirectDisplayID?
    private var panelMaximum: Int?
    private var intent: Int?
    private var failures = 0
    private var dial = PhysicalDial()
    private var appliedWhite: Double?
    private var lastVerification: TimeInterval = 0
    private var lastStatus: BrightnessStatus?
    private var stopped = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(config: Calibration, helper: URL, changed: @escaping (BrightnessStatus) -> Void) throws {
        self.config = config
        self.changed = changed
        ramp = try ColorRamp(profile: config.profileURL)
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw DimmerError.message("未找到 m1ddc 调光工具")
        }
        ddc = DDC(binary: helper, display: config.displayUUID)
        level = max(0, min(100, prefs.integer(forKey: "level")))
        paused = prefs.bool(forKey: "paused")
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.schedule(deadline: .now())
        timer.resume()
    }

    func setLevel(_ value: Int) {
        queue.async {
            guard !self.paused, !self.suspended else { return }
            self.intent = max(0, min(100, value))
            self.failures = 0
            self.dial.reset()
            self.schedule(0)
        }
    }

    func togglePause() {
        queue.async {
            self.paused.toggle()
            self.prefs.set(self.paused, forKey: "paused")
            if self.paused { self.restoreProfile() }
            self.forgetConnection()
            self.schedule(0)
        }
    }

    func desktopChanged(suspended: Bool) {
        queue.async {
            self.suspended = suspended
            self.forgetConnection()
            self.schedule(suspended ? 4 : 0.2)
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            timer.cancel()
            restoreProfile()
        }
    }

    private func restoreProfile() {
        guard let id = currentDisplay, let appliedWhite, id == connectedDisplay(config.displayUUID),
              selectedProfile(id) == config.profileURL, ramp.matches(id, white: appliedWhite) else { return }
        try? ramp.apply(to: id, white: ramp.peak)
    }

    private func forgetConnection() {
        currentDisplay = nil
        panelMaximum = nil
        intent = nil
        appliedWhite = nil
        lastVerification = 0
        failures = 0
        dial.reset()
    }

    private func schedule(_ seconds: Double) {
        if !stopped { timer.schedule(deadline: .now() + seconds, leeway: .milliseconds(seconds < 1 ? 30 : 180)) }
    }

    private func publish(_ text: String, available: Bool = false, preview: Int? = nil) {
        let status = BrightnessStatus(level: preview ?? level, detail: text, available: available, paused: paused)
        guard status != lastStatus else { return }
        lastStatus = status
        logger.info("Level \(status.level, privacy: .public), \(text, privacy: .public)")
        DispatchQueue.main.async { [changed] in changed(status) }
    }

    private func poll() {
        guard !stopped else { return }
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        guard !paused, !suspended, !locked else {
            forgetConnection()
            publish(paused ? "已暂停映射" : "等待屏幕唤醒")
            schedule(5)
            return
        }
        guard let id = connectedDisplay(config.displayUUID) else {
            forgetConnection()
            publish("等待连接 " + config.displayName)
            schedule(4)
            return
        }
        guard selectedProfile(id) == config.profileURL else {
            forgetConnection()
            publish("等待选择夜间颜色描述文件")
            schedule(3)
            return
        }
        if currentDisplay != id {
            currentDisplay = id
            panelMaximum = nil
            appliedWhite = nil
            dial.reset()
        }
        do {
            if panelMaximum == nil { panelMaximum = try ddc.read("max") }
            guard let maximum = panelMaximum, config.curve.isValid(for: maximum) else {
                throw DimmerError.message("校准端点超出了显示器的硬件范围")
            }
            let raw = try ddc.read()
            guard raw <= maximum else { throw DimmerError.message("显示器亮度读数超出量程") }
            if let intent {
                try commit(intent, raw: raw, display: id)
            } else {
                let expected = config.curve.output(at: level).hardware
                switch dial.observe(raw, expected: expected, level: level, panelMaximum: maximum, now: now) {
                case .idle: try commit(level, raw: raw, display: id)
                case .tracking(let preview):
                    publish("机身按键调节中", available: true, preview: preview)
                    failures = 0
                    schedule(0.22)
                    return
                case .apply(let newLevel):
                    intent = newLevel
                    try commit(newLevel, raw: raw, display: id)
                }
            }
            failures = 0
            schedule(1.25)
        } catch {
            failures = min(5, failures + 1)
            if failures >= 3 { intent = nil; dial.reset(); panelMaximum = nil }
            publish(error.localizedDescription)
            schedule(min(24, pow(2, Double(failures - 1))))
        }
    }

    private func commit(_ value: Int, raw: Int, display: CGDirectDisplayID) throws {
        guard connectedDisplay(config.displayUUID) == display, selectedProfile(display) == config.profileURL else {
            throw DimmerError.message("显示器设置已变更")
        }
        let output = config.curve.output(at: value)
        if raw != output.hardware {
            try ddc.write(output.hardware)
            // The monitor can acknowledge a write before the backlight register settles.
            var confirmed = try ddc.read()
            if confirmed != output.hardware {
                Thread.sleep(forTimeInterval: 0.09)
                confirmed = try ddc.read()
            }
            guard confirmed == output.hardware else { throw DimmerError.message("等待显示器确认亮度") }
        }
        if appliedWhite != output.white || now - lastVerification > 8 {
            guard connectedDisplay(config.displayUUID) == display, selectedProfile(display) == config.profileURL else {
                throw DimmerError.message("显示器设置已变更")
            }
            if (appliedWhite != nil && appliedWhite != output.white) || !ramp.matches(display, white: output.white) {
                try ramp.apply(to: display, white: output.white)
                guard ramp.matches(display, white: output.white) else { throw DimmerError.message("等待外接屏确认软件调光") }
            }
            appliedWhite = output.white
            lastVerification = now
        }
        if level != value || prefs.object(forKey: "level") == nil { prefs.set(value, forKey: "level") }
        level = value
        intent = nil
        publish("机身 \(output.hardware) · 白色输出 \(Int((output.white * 100).rounded()))%", available: true)
    }
}
