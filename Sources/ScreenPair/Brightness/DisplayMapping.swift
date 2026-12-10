import Foundation

struct BrightnessEditorValues {
    let maximum: Int
    let level: Int
    let curve: BrightnessCurve
}

struct BrightnessStatus: Equatable {
    let calibration: Calibration?
    let level: Int
    let available: BrightnessTarget?
}

// All operations for one UUID are serialized, including DDC readback and preview rollback.
final class DisplayMapping {
    private struct Connection {
        let target: BrightnessTarget
        let maximum: Int
        let ramp: ColorRamp
    }
    private struct Preview {
        let connection: Connection
        let hardware: Int
        let transfer: ColorRamp
        var level: Int
        var modified = false
    }
    private let device: BrightnessDevice
    private let store: BrightnessStore
    private(set) var config: Calibration?
    var paused: Bool
    private var connection: Connection?
    private var preview: Preview?
    private var applied: (Connection, Double)?
    private var lastVerification: TimeInterval = 0
    private var dial = PhysicalDial()
    private var tracking: Int?
    private var intent: Int?
    private var available: BrightnessTarget?
    private var rollbackPending = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(device: BrightnessDevice, config: Calibration?, store: BrightnessStore, paused: Bool) {
        self.device = device
        self.config = config
        self.store = store
        self.paused = paused
    }

    var status: BrightnessStatus {
        BrightnessStatus(calibration: config, level: preview?.level ?? tracking ?? config?.level ?? 0,
                         available: paused || rollbackPending ? nil : available)
    }

    func step(_ direction: BrightnessStep) {
        guard let config, !paused, !rollbackPending, available != nil else { return }
        if let level = preview?.level {
            preview?.level = direction.next(from: level)
            return
        }
        intent = direction.next(from: intent ?? tracking ?? config.level)
        dial.reset()
        tracking = nil
    }

    func invalidate() {
        connection = nil
        lastVerification = -.infinity
        available = nil
        tracking = nil
        intent = nil
        dial.reset()
    }

    private func check(_ target: BrightnessTarget) throws {
        guard device.target == target else { throw DimmerError.message("显示器连接或颜色描述文件已更改") }
    }

    private func connect(_ target: BrightnessTarget) throws -> Connection {
        if let connection, connection.target == target { return connection }
        let maximum = try device.maximum()
        guard (1...65535).contains(maximum) else { throw DimmerError.message("显示器未报告有效的 DDC 背光范围") }
        let result = Connection(target: target, maximum: maximum, ramp: try device.original(target))
        try check(target)
        connection = result
        dial.reset()
        return result
    }

    private func read(_ connection: Connection) throws -> Int {
        try check(connection.target)
        let value = try device.read()
        guard (0...connection.maximum).contains(value) else { throw DimmerError.message("背光读数超出显示器报告的范围") }
        return value
    }

    private func setHardware(_ value: Int, raw: Int, on connection: Connection) throws {
        guard value != raw else { return }
        try check(connection.target)
        try device.write(value)
        if try read(connection) != value {
            Thread.sleep(forTimeInterval: 0.09)
            guard try read(connection) == value else { throw DimmerError.message("等待显示器确认背光") }
        }
    }

    private func apply(_ curve: BrightnessCurve, level: Int, raw: Int, on connection: Connection) throws {
        guard curve.isValid(for: connection.maximum) else { throw DimmerError.message("背光端点超过了显示器的量程") }
        let output = curve.output(at: level), target = connection.target
        try setHardware(output.hardware, raw: raw, on: connection)
        try check(target)
        if applied?.0.target != target || applied?.1 != output.white || now - lastVerification >= 8 {
            if !device.matches(connection.ramp, white: output.white, on: target) {
                try check(target)
                try device.apply(connection.ramp, white: output.white, to: target)
                applied = (connection, output.white)
                guard device.matches(connection.ramp, white: output.white, on: target) else {
                    throw DimmerError.message("等待显示器确认白色上限")
                }
            }
            applied = (connection, output.white)
            lastVerification = now
        }
    }

    func poll() throws -> TimeInterval {
        if rollbackPending { try cancel() }
        if paused { try restoreProfile(); return 4 }
        guard preview == nil, var config else { return 4 }
        guard let target = device.target, target.profile == config.profileURL else { invalidate(); return 3 }
        let connection = try connect(target)
        guard config.curve.isValid(for: connection.maximum) else { throw DimmerError.message("背光端点超过了显示器的量程") }
        let raw = try read(connection)
        var value = intent ?? config.level
        if intent == nil {
            let expected = config.curve.output(at: value).hardware
            switch dial.observe(raw, expected: expected, level: value, panelMaximum: connection.maximum, now: now) {
            case .idle: break
            case .tracking(let proposed):
                tracking = proposed
                available = target
                return 0.22
            case .apply(let proposed): value = proposed
            }
        }
        intent = value // Keep partial writes out of the physical dial on retry.
        try apply(config.curve, level: value, raw: raw, on: connection)
        if config.level != value {
            config.level = value
            try store.save(config)
            self.config = config
        }
        intent = nil
        tracking = nil
        available = target
        return 1.25
    }

    func failedPoll() { available = nil; connection = nil; lastVerification = -.infinity }

    func begin() throws -> BrightnessEditorValues {
        if rollbackPending, let preview, let target = device.target, target.profile != preview.connection.target.profile {
            // The user explicitly selected a new profile. Never replay the old LUT onto it.
            self.preview = nil
            applied = nil
            rollbackPending = false
        }
        if preview != nil { try cancel() }
        if intent != nil { _ = try poll() }
        guard let target = device.target else { throw DimmerError.message("屏幕处于镜像、休眠状态或缺少当前 ICC 描述文件") }
        let connection = try connect(target)
        let raw = try read(connection), transfer = try device.capture(target)
        try check(target)
        let level = config?.level ?? Int((Double(raw) * 100 / Double(connection.maximum)).rounded())
        available = config?.profileURL == target.profile ? target : nil
        preview = Preview(connection: connection, hardware: raw, transfer: transfer, level: level)
        dial.reset()
        tracking = nil
        let curve = config?.curve ?? BrightnessCurve(maximumHardware: connection.maximum, lowWhite: 1, highWhite: 1)
        return BrightnessEditorValues(maximum: connection.maximum, level: level, curve: curve)
    }

    func preview(_ curve: BrightnessCurve, level: Int) throws {
        guard let session = preview, !rollbackPending else { throw DimmerError.message("请重新选择显示器") }
        let raw = try read(session.connection)
        preview?.modified = true
        try apply(curve, level: level, raw: raw, on: session.connection)
    }

    func save(_ curve: BrightnessCurve, name: String) throws {
        guard let session = preview, !rollbackPending else { throw DimmerError.message("请重新选择显示器") }
        try check(session.connection.target)
        guard curve.isValid(for: session.connection.maximum) else { throw DimmerError.message("背光端点超过了显示器的量程") }
        if paused { try restorePreview(session) }
        else { try preview(curve, level: session.level) }
        let config = Calibration(displayUUID: device.uuid, displayName: name, profilePath: session.connection.target.profile.path,
                                 curve: curve, level: session.level)
        try store.save(config)
        self.config = config
        available = session.connection.target
        preview = nil
    }

    private func restorePreview(_ session: Preview) throws {
        guard session.modified else { return }
        // After reconnect the same UUID may have a new transient display ID.
        guard let target = device.target, target.profile == session.connection.target.profile else {
            throw DimmerError.message("等待恢复原显示器和颜色描述文件")
        }
        let connection = try connect(target)
        try setHardware(session.hardware, raw: read(connection), on: connection)
        try check(target)
        try device.apply(session.transfer, white: session.transfer.peak, to: target)
        applied = config.flatMap { config in
            let white = config.curve.output(at: config.level).white
            return !paused && config.profileURL == target.profile && device.matches(connection.ramp, white: white, on: target)
                ? (connection, white) : nil
        }
    }

    func cancel() throws {
        if let preview {
            rollbackPending = true
            try restorePreview(preview)
        }
        rollbackPending = false
        preview = nil
        invalidate()
    }

    func restoreProfile() throws {
        guard preview == nil, let (connection, white) = applied, let target = device.target,
              target.profile == connection.target.profile else { return }
        if device.matches(connection.ramp, white: white, on: target) {
            try check(target)
            try device.apply(connection.ramp, white: connection.ramp.peak, to: target)
        }
        applied = nil
    }
}
