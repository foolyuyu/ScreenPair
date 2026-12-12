import Foundation

struct BrightnessEditorValues {
    let maximum: Int?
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
        let maximum: Int?
        let ramp: ColorRamp
    }
    private struct Preview {
        let connection: Connection
        let hardware: Int?
        let transfer: ColorRamp
        var curve: BrightnessCurve
        var level: Int
        var modified = false
        var changedBacklight = false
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
    private enum Control { case backlight, white }
    private var lastWrite: (control: Control, finished: TimeInterval)?
    static let handoffInterval: TimeInterval = 0.18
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
        // readback. Reconcile the interrupted step when the display returns.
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

    private func connect(_ target: BrightnessTarget, needsBacklight: Bool = true) throws -> Connection {
        if let connection, connection.target == target, !needsBacklight || connection.maximum != nil {
            return connection
        }
        let maximum = needsBacklight ? try device.maximum() : nil
        if let maximum, !(1...65535).contains(maximum) { throw DimmerError.message("显示器未报告有效的 DDC 背光范围") }
        let result = Connection(target: target, maximum: maximum, ramp: try device.original(target))
        try check(target)
        connection = result
        dial.reset()
        return result
    }

    private func read(_ connection: Connection) throws -> Int {
        guard let maximum = connection.maximum else { throw DimmerError.message("未连接背光控制") }
        try check(connection.target)
        let value = try device.read()
        guard (0...maximum).contains(value) else { throw DimmerError.message("背光读数超出显示器报告的范围") }
        hardware = value
        return value
    }

    // Even a completed DDC transaction can be followed by a visible panel
    // transition. Leave a quiet interval only when switching controls, including
    // on a fast reversal, a preview jump, or rollback. This runs off the UI thread.
    private func prepare(_ control: Control, on target: BrightnessTarget) throws {
        if let lastWrite, lastWrite.control != control {
            let remaining = lastWrite.finished + Self.handoffInterval - now
            if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
        }
        try check(target)
    }

    private func writeHardware(_ value: Int, on connection: Connection) throws {
        try prepare(.backlight, on: connection.target)
        defer { lastWrite = (.backlight, now) }
        preview?.changedBacklight = true
        try device.write(value)
        hardware = value
        lastVerification = -.infinity
    }

    private func writeWhite(_ ramp: ColorRamp, white: Double, on target: BrightnessTarget) throws {
        try prepare(.white, on: target)
        defer { lastWrite = (.white, now) }
        try device.apply(ramp, white: white, to: target)
        lastVerification = -.infinity
    }

    private func confirmHardware(_ value: Int, on connection: Connection) throws {
        if try read(connection) != value {
            Thread.sleep(forTimeInterval: 0.09)
            guard try read(connection) == value else { throw DimmerError.message("等待显示器确认背光") }
        }
    }

    private func apply(_ curve: BrightnessCurve, level: Int, raw: Int?, on connection: Connection) throws {
        guard curve.isValid(for: connection.maximum) else { throw DimmerError.message("背光端点超过了显示器的量程") }
        let output = curve.output(at: level), target = connection.target
        try check(target)
        let previous = applied.flatMap { $0.0.target == target ? $0.1 : nil }
        let verifyWhite = previous != output.white || now - lastVerification >= 8
        let changeWhite = verifyWhite && !device.matches(connection.ramp, white: output.white, on: target)
        func setBacklight(_ value: Int) throws {
            try writeHardware(value, on: connection)
            try confirmHardware(value, on: connection)
        }
        // Follow the same path for a jump across the crossover as for single
        // keys. Reduce the backlight first, or brighten it last.
        if let value = output.hardware, let raw, value < raw { try setBacklight(value) }
        if changeWhite {
            try writeWhite(connection.ramp, white: output.white, on: target)
            applied = (connection, output.white)
        }
        if let value = output.hardware, let raw, value > raw { try setBacklight(value) }
        try check(target)
        if verifyWhite {
            if changeWhite && !device.matches(connection.ramp, white: output.white, on: target) {
                throw DimmerError.message("等待显示器确认白色上限")
            }
            applied = (connection, output.white)
            lastVerification = now
        }
    }

    // No DDC transaction runs during a software fade.
    private func fade(to white: Double, on connection: Connection) throws {
        let start = applied.flatMap { $0.0.target == connection.target ? $0.1 : nil }
        guard start != white else { return }
        try prepare(.white, on: connection.target)
        let beginning = now
        let frames = start.map { abs($0 - white) > 0.04 ? 16 : 8 } ?? 1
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
            let gain = index == frames ? white : from * pow(white / from, progress)
            try writeWhite(connection.ramp, white: gain, on: connection.target)
            previous = now
            applied = (connection, gain)
        }
    }

    private func advance(_ run: KeyboardRun, curve: BrightnessCurve, on connection: Connection) throws -> TimeInterval {
        let direction: BrightnessStep = run.goal > run.shown ? .up : .down
        let level = direction.next(from: run.shown)
        let output = curve.output(at: level)
        if preview == nil { intent = level }
        else { preview?.modified = true }
        try check(connection.target)
        // A regular keyboard step touches one control. Coming from a slider
        // preview or a physical dial edit may require both, in sequence.
        if let value = output.hardware, let hardware, hardware > value { try writeHardware(value, on: connection) }
        try fade(to: output.white, on: connection)
        if let value = output.hardware, hardware != value { try writeHardware(value, on: connection) }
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
            let raw = session.curve.mode == .software ? nil : try read(session.connection)
            try apply(session.curve, level: session.level, raw: raw, on: session.connection)
            self.keyboard = nil
            return 4
        }
        guard var config else { return 4 }
        guard let target = device.target, target.profile == config.profileURL else { invalidate(); return 3 }
        let usesBacklight = config.curve.mode != .software
        let connection = try connect(target, needsBacklight: usesBacklight)
        guard config.curve.isValid(for: connection.maximum) else { throw DimmerError.message("背光端点超过了显示器的量程") }
        if let keyboard, hasPendingStep {
            return try advance(keyboard, curve: config.curve, on: connection)
        }
        let raw = usesBacklight ? try read(connection) : nil
        if let interruptedLevel {
            let pending = config.curve.output(at: interruptedLevel)
            let stored = config.curve.output(at: config.level)
            // Equal (or absent) hardware values cannot confirm a software fade.
            // Only keep a step that actually reached its last frame.
            let completed = stored.hardware != pending.hardware || applied?.1 == pending.white
            if intent == nil, completed, raw == pending.hardware {
                intent = interruptedLevel
            }
            self.interruptedLevel = nil
        }
        var value = intent ?? config.level
        if intent == nil, let raw, let maximum = connection.maximum, let mapped = config.curve.output(at: value).hardware {
            let expected = config.curve.mode == nil ? config.curve.previousHardware(at: value) : mapped
            switch dial.observe(raw, expected: expected, level: value, panelMaximum: maximum, now: now) {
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
        if config.level != value || config.curve.mode == nil {
            config.level = value
            if config.curve.mode == nil { config.curve.mode = .split }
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
        // A failed DDC probe only disables the hardware option in the editor.
        // A software calibration needs the display and its ICC profile alone.
        let raw = try? read(connect(target))
        let connection = try connect(target, needsBacklight: false)
        let maximum = raw == nil ? nil : connection.maximum
        let snapshot = try device.capture(target)
        // CoreGraphics can return an all-zero table when no custom ramp is active.
        // Cancelling a preview must never install a black transfer table.
        let transfer = snapshot.peak > 0 ? snapshot : connection.ramp
        try check(target)
        let curve = config.flatMap { $0.curve.isValid(for: maximum) ? $0.curve : nil }
            ?? BrightnessCurve.softwareDefault(maximum: maximum)
        let level = config?.level ?? curve.nearestLevel(forWhite: transfer.peak)
        available = config?.profileURL == target.profile ? target : nil
        preview = Preview(connection: connection, hardware: raw, transfer: transfer, curve: curve, level: level)
        dial.reset()
        tracking = nil
        return BrightnessEditorValues(maximum: maximum, level: level, curve: curve)
    }

    func preview(_ curve: BrightnessCurve, level: Int) throws {
        guard let session = preview, !rollbackPending else { throw DimmerError.message("请重新选择显示器") }
        keyboard = nil
        if curve.mode == .software { try restoreBacklight(session, on: session.connection) }
        let raw = curve.mode == .software ? nil : try read(session.connection)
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

    private func restoreBacklight(_ session: Preview, on connection: Connection) throws {
        guard session.changedBacklight, let original = session.hardware else { return }
        if try read(connection) != original {
            try writeHardware(original, on: connection)
            try confirmHardware(original, on: connection)
        }
        preview?.changedBacklight = false
    }

    private func restorePreview(_ session: Preview) throws {
        guard session.modified else { return }
        // After reconnect the same UUID may have a new transient display ID.
        guard let target = device.target, target.profile == session.connection.target.profile else {
            throw DimmerError.message("等待恢复原显示器和颜色描述文件")
        }
        let connection = try connect(target, needsBacklight: session.changedBacklight)
        try restoreBacklight(session, on: connection)
        try check(target)
        if !device.matches(session.transfer, white: session.transfer.peak, on: target) {
            try writeWhite(session.transfer, white: session.transfer.peak, on: target)
        }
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
            try writeWhite(connection.ramp, white: connection.ramp.peak, on: target)
        }
        applied = nil
    }
}
