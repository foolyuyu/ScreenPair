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
        var curve: BrightnessCurve
        var level: Int
        var modified = false
    }
    private struct KeyboardRun {
        var shown: Int
        var goal: Int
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
    private var interruptedLevel: Int?
    private var keyboard: KeyboardRun?
    private var hardware: Int?
    private var available: BrightnessTarget?
    private var rollbackPending = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(device: BrightnessDevice, config: Calibration?, store: BrightnessStore, paused: Bool) {
        self.device = device
        self.config = config
        self.store = store
        self.paused = paused
    }

    var hasPendingStep: Bool { keyboard.map { $0.shown != $0.goal } ?? false }

    var status: BrightnessStatus {
        BrightnessStatus(calibration: config, level: keyboard?.shown ?? preview?.level ?? tracking ?? config?.level ?? 0,
                         available: paused || rollbackPending ? nil : available)
    }

    @discardableResult
    func step(_ direction: BrightnessStep, repeated: Bool = false) -> Bool {
        guard let config, !paused, !rollbackPending, available != nil else { return false }
        let base = preview?.level ?? tracking ?? config.level
        var run = keyboard ?? KeyboardRun(shown: base, goal: base)
        guard !repeated || run.shown == run.goal else { return false }
        let next = direction.next(from: run.goal)
        guard next != run.goal else { return false }
        run.goal = next
        keyboard = run
        preview?.level = next
        dial.reset()
        tracking = nil
        return true
    }

    func invalidate() {
        // A sleep or unplug can arrive between the last key write and its
        // readback. Recognize it on return only if the panel confirms it.
        if let intent { interruptedLevel = intent }
        connection = nil
        lastVerification = -.infinity
        available = nil
        tracking = nil
        intent = nil
        keyboard = nil
        hardware = nil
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
        hardware = value
        return value
    }

    private func writeHardware(_ value: Int, on connection: Connection) throws {
        try check(connection.target)
        try device.write(value)
    }

    private func confirmHardware(_ value: Int, on connection: Connection) throws {
        if try read(connection) != value {
            Thread.sleep(forTimeInterval: 0.09)
            guard try read(connection) == value else { throw DimmerError.message("等待显示器确认背光") }
        }
    }

    private func apply(_ curve: BrightnessCurve, level: Int, raw: Int, on connection: Connection) throws {
        guard curve.isValid(for: connection.maximum) else { throw DimmerError.message("背光端点超过了显示器的量程") }
        let output = curve.output(at: level), target = connection.target
        try check(target)
        let previous = applied.flatMap { $0.0.target == target ? $0.1 : nil }
        let verifyWhite = previous != output.white || now - lastVerification >= 8
        let changeWhite = verifyWhite && !device.matches(connection.ramp, white: output.white, on: target)
        let changeHardware = raw != output.hardware
        let whiteFirst = output.hardware < raw && output.white < (previous ?? output.white)

        func writeWhite() throws {
            try check(target)
            try device.apply(connection.ramp, white: output.white, to: target)
            // Retain ownership for pause/quit even if the second write fails.
            applied = (connection, output.white)
            lastVerification = -.infinity
        }

        // Keep the two writes adjacent. Dimming limits white before the panel
        // starts to change; brightening starts the slower backlight first.
        if changeWhite && whiteFirst { try writeWhite() }
        if changeHardware { try writeHardware(output.hardware, on: connection) }
        if changeWhite && !whiteFirst { try writeWhite() }
        if changeHardware { try confirmHardware(output.hardware, on: connection) }
        try check(target)
        if verifyWhite {
            if changeWhite && !device.matches(connection.ramp, white: output.white, on: target) {
                throw DimmerError.message("等待显示器确认白色上限")
            }
            applied = (connection, output.white)
            lastVerification = now
        }
    }

    // Use the same calibrated endpoints as the dial. A single key changes one
    // grid position, but the digital gain moves in small, monotonic increments
    // while m1ddc is busy. All updates, including rollback, stay on this worker.
    private func fade(to white: Double, on connection: Connection) throws {
        let start = applied.flatMap { $0.0.target == connection.target ? $0.1 : nil }
        guard start != white else { return }
        let beginning = now
        let frames = start == nil ? 1 : 8
        let from = start ?? white
        var previous = beginning
        for index in 1...frames {
            let progress = Double(index) / Double(frames)
            if frames > 1 {
                // A blocked display driver can eat a frame. Avoid replaying
                // several delayed table updates on the same refresh.
                let deadline = max(beginning + BrightnessKeyPacing.interval * progress, previous + 1 / 120)
                let remaining = deadline - now
                if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
            }
            try check(connection.target)
            let gain = index == frames ? white : from * pow(white / from, progress)
            try device.apply(connection.ramp, white: gain, to: connection.target)
            previous = now
            applied = (connection, gain)
            lastVerification = -.infinity
        }
    }

    private func advance(_ run: KeyboardRun, curve: BrightnessCurve, on connection: Connection) throws -> TimeInterval {
        let direction: BrightnessStep = run.goal > run.shown ? .up : .down
        let level = direction.next(from: run.shown)
        let output = curve.output(at: level)
        if preview == nil { intent = level }
        else { preview?.modified = true }
        try check(connection.target)
        if hardware != output.hardware {
            try device.write(output.hardware) { try fade(to: output.white, on: connection) }
            hardware = output.hardware
        } else {
            try fade(to: output.white, on: connection)
        }
        try check(connection.target)
        keyboard?.shown = level
        // Checking each intermediate backlight twice would stall both the fade
        // and input for several frames. Verify the last step once input settles.
        return level == run.goal ? 0.16 : 0
    }

    func poll() throws -> TimeInterval {
        if rollbackPending { try cancel() }
        if paused { try restoreProfile(); return 4 }
        if let session = preview {
            // Test the draft with the keys. Only Save can commit it.
            guard let keyboard else { return 4 }
            if hasPendingStep {
                guard session.curve.isValid(for: session.connection.maximum) else {
                    throw DimmerError.message("背光端点超过了显示器的量程")
                }
                return try advance(keyboard, curve: session.curve, on: session.connection)
            }
            try apply(session.curve, level: session.level, raw: read(session.connection), on: session.connection)
            self.keyboard = nil
            return 4
        }
        guard var config else { return 4 }
        guard let target = device.target, target.profile == config.profileURL else { invalidate(); return 3 }
        let connection = try connect(target)
        guard config.curve.isValid(for: connection.maximum) else { throw DimmerError.message("背光端点超过了显示器的量程") }
        if let keyboard, hasPendingStep {
            return try advance(keyboard, curve: config.curve, on: connection)
        }
        let raw = try read(connection)
        if let interruptedLevel {
            if intent == nil, raw == config.curve.output(at: interruptedLevel).hardware {
                intent = interruptedLevel
            }
            self.interruptedLevel = nil
        }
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
        keyboard = nil
        tracking = nil
        available = target
        return 1.25
    }

    func failedPoll() {
        if let keyboard, preview == nil { intent = keyboard.goal }
        keyboard = nil
        hardware = nil
        available = nil
        connection = nil
        lastVerification = -.infinity
    }

    func finishKeyboardRun() throws {
        guard let keyboard, preview == nil else { return }
        intent = keyboard.goal
        self.keyboard = nil
        _ = try poll()
    }

    func begin() throws -> BrightnessEditorValues {
        if rollbackPending, let preview, let target = device.target, target.profile != preview.connection.target.profile {
            // The user explicitly selected a new profile. Never replay the old LUT onto it.
            self.preview = nil
            applied = nil
            rollbackPending = false
        }
        if preview != nil { try cancel() }
        try finishKeyboardRun()
        if intent != nil { _ = try poll() }
        guard let target = device.target else { throw DimmerError.message("屏幕处于镜像、休眠状态或缺少当前 ICC 描述文件") }
        let connection = try connect(target)
        let raw = try read(connection), snapshot = try device.capture(target)
        // CoreGraphics can return an all-zero table when no custom ramp is active.
        // Cancelling a preview must never install a black transfer table.
        let transfer = snapshot.peak > 0 ? snapshot : connection.ramp
        try check(target)
        let level = config?.level ?? Int((Double(raw) * 100 / Double(connection.maximum)).rounded())
        available = config?.profileURL == target.profile ? target : nil
        let curve = config?.curve ?? BrightnessCurve(maximumHardware: connection.maximum, lowWhite: 1, highWhite: 1)
        preview = Preview(connection: connection, hardware: raw, transfer: transfer, curve: curve, level: level)
        dial.reset()
        tracking = nil
        return BrightnessEditorValues(maximum: connection.maximum, level: level, curve: curve)
    }

    func preview(_ curve: BrightnessCurve, level: Int) throws {
        guard let session = preview, !rollbackPending else { throw DimmerError.message("请重新选择显示器") }
        keyboard = nil
        let raw = try read(session.connection)
        preview?.modified = true
        try apply(curve, level: level, raw: raw, on: session.connection)
        preview?.curve = curve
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
        if try read(connection) != session.hardware {
            try writeHardware(session.hardware, on: connection)
            try confirmHardware(session.hardware, on: connection)
        }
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
