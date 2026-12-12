import AppKit
import ColorSync

func externalDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }
}

func monitorUUID(_ id: CGDirectDisplayID) -> UUID? {
    guard let actual = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
    return UUID(uuidString: CFUUIDCreateString(nil, actual) as String)
}

func connectedDisplay(_ uuid: UUID) -> CGDirectDisplayID? {
    externalDisplayIDs().first { id in
        CGDisplayIsInMirrorSet(id) == 0 && CGDisplayIsActive(id) != 0 &&
            CGDisplayIsAsleep(id) == 0 && monitorUUID(id) == uuid
    }
}

func selectedProfile(_ display: CGDirectDisplayID) -> URL? {
    guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
          let info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid)?
            .takeRetainedValue() as? [String: Any],
          let factory = info[kColorSyncFactoryProfiles.takeUnretainedValue() as String] as? [String: Any],
          let mode = factory[kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String] as? String else { return nil }
    let custom = info[kColorSyncCustomProfiles.takeUnretainedValue() as String] as? [String: Any]
    let original = factory[mode] as? [String: Any]
    let url = custom?[mode] as? URL ?? original?[kColorSyncDeviceProfileURL.takeUnretainedValue() as String] as? URL
    return url?.standardizedFileURL
}

struct ColorRamp {
    let channels: [[Float]]
    var peak: Double { Double(channels.compactMap(\.last).max() ?? 0) }

    init(profile: URL) throws {
        let bad = DimmerError.message("当前颜色描述文件缺少可用的 RGB 校准曲线")
        guard let profile = ColorSyncProfileCreateWithURL(profile as CFURL, nil)?.takeRetainedValue() else { throw bad }
        guard let data = ColorSyncProfileCopyTag(profile, "vcgt" as CFString)?.takeRetainedValue() else {
            let identity = (0..<1024).map { Float($0) / 1023 }
            channels = Array(repeating: identity, count: 3)
            return
        }
        let bytes = [UInt8](data as Data)
        guard bytes.count >= 18, Array(bytes[0..<4]) == Array("vcgt".utf8),
              bytes[8..<12].allSatisfy({ $0 == 0 }) else { throw bad }
        func word(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
        let colors = word(12), count = word(14), width = word(16)
        guard [1, 3].contains(colors), count >= 2, [1, 2].contains(width),
              bytes.count >= 18 + colors * count * width else { throw bad }
        let curves: [[Float]] = (0..<colors).map { channel in
            (0..<count).map { i in
                let pos = 18 + (channel * count + i) * width
                return width == 1 ? Float(bytes[pos]) / 255 : Float(word(pos)) / 65535
            }
        }
        channels = colors == 1 ? Array(repeating: curves[0], count: 3) : curves
        guard peak > 0, channels.allSatisfy({ channel in
            zip(channel, channel.dropFirst()).allSatisfy { $0.0 <= $0.1 }
        }) else { throw bad }
    }

    init(channels: [[Float]]) { self.channels = channels }

    static func snapshot(_ display: CGDirectDisplayID) throws -> ColorRamp {
        let count = Int(CGDisplayGammaTableCapacity(display))
        let error = DimmerError.message("无法读取这块屏当前的校准曲线")
        guard (2...65536).contains(count) else { throw error }
        var r = [Float](repeating: 0, count: count), g = r, b = r, used: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, UInt32(count), &r, &g, &b, &used) == .success,
              (2...count).contains(Int(used)) else { throw error }
        return ColorRamp(channels: [r, g, b].map { Array($0.prefix(Int(used))) })
    }

    func apply(to display: CGDirectDisplayID, white: Double) throws {
        guard peak > 0, white.isFinite, white > 0, white <= 1 else {
            throw DimmerError.message("无法应用空白或无效的显示器校准曲线")
        }
        let scale = Float(white / peak)
        let rgb = channels.map { $0.map { min(1, $0 * scale) } }
        guard CGSetDisplayTransferByTable(display, UInt32(rgb[0].count), rgb[0], rgb[1], rgb[2]) == .success else {
            throw DimmerError.message("macOS 尚未应用外接屏的亮度曲线")
        }
    }

    func matches(_ display: CGDirectDisplayID, white: Double) -> Bool {
        guard let actual = try? Self.snapshot(display).channels else { return false }
        let used = actual[0].count, scale = peak == 0 ? 1 : Float(white / peak)
        for ch in 0..<3 {
            for fraction in [0.25, 0.5, 1.0] {
                let i = Int((Double(used - 1) * fraction).rounded())
                let j = Int((Double(channels[ch].count - 1) * fraction).rounded())
                if abs(actual[ch][i] - channels[ch][j] * scale) > 0.004 { return false }
            }
        }
        return true
    }
}

/// m1ddc has its own I²C retries. Keep each transaction off the UI thread and
/// bound its lifetime so a sleeping or unplugged monitor cannot hang the menu.
struct DDC {
    let binary: URL
    let display: UUID

    private func run(_ args: [String], duringTransfer: () throws -> Void = {}) throws -> String {
        let task = Process(), pipe = Pipe(), finished = DispatchSemaphore(value: 0)
        task.executableURL = binary
        task.arguments = ["display", display.uuidString] + args
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { _ in finished.signal() }
        try task.run()
        // The helper performs the I²C transfer in its own process. Use that time
        // for the fade, even on panels that take a long time to acknowledge.
        let deadline = DispatchTime.now() + 2.5
        let transition = Result { try duringTransfer() }
        if finished.wait(timeout: deadline) == .timedOut {
            if task.isRunning { task.terminate() }
            if finished.wait(timeout: .now() + 0.2) == .timedOut, task.isRunning {
                _ = kill(task.processIdentifier, SIGKILL)
            }
            throw DimmerError.message("显示器暂未响应 DDC")
        }
        try transition.get()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard task.terminationStatus == 0, let result = String(data: data, encoding: .utf8) else {
            throw DimmerError.message("显示器未响应 DDC/CI 亮度命令")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func read(_ verb: String = "get") throws -> Int {
        guard let n = Int(try run([verb, "luminance"])), (0...65535).contains(n) else {
            throw DimmerError.message("外接屏返回了无效的亮度读数")
        }
        return n
    }

    func write(_ value: Int, duringTransfer: () throws -> Void) throws {
        _ = try run(["set", "luminance", String(value)], duringTransfer: duringTransfer)
    }
}

struct BrightnessTarget: Equatable {
    let display: CGDirectDisplayID
    let profile: URL
}

protocol BrightnessDevice {
    var uuid: UUID { get }
    var target: BrightnessTarget? { get }
    func maximum() throws -> Int
    func read() throws -> Int
    func write(_ value: Int, duringTransfer: () throws -> Void) throws
    func original(_ target: BrightnessTarget) throws -> ColorRamp
    func capture(_ target: BrightnessTarget) throws -> ColorRamp
    func apply(_ ramp: ColorRamp, white: Double, to target: BrightnessTarget) throws
    func matches(_ ramp: ColorRamp, white: Double, on target: BrightnessTarget) -> Bool
}

extension BrightnessDevice {
    func write(_ value: Int) throws { try write(value, duringTransfer: {}) }
}

// Workspace notifications can arrive while a helper process is reading a monitor.
// Share the sleep/session gate with workers so they recheck it before each write.
final class BrightnessDesktop {
    private let lock = NSLock()
    private var suspended = false
    func setSuspended(_ value: Bool) { lock.withLock { suspended = value } }
    var active: Bool { !lock.withLock { suspended } && DisplayTopology.sessionActive }
}

struct BrightnessMonitor: BrightnessDevice {
    let ddc: DDC
    let desktop: BrightnessDesktop
    var uuid: UUID { ddc.display }
    var target: BrightnessTarget? {
        guard desktop.active, let id = connectedDisplay(uuid), let profile = selectedProfile(id) else { return nil }
        return BrightnessTarget(display: id, profile: profile)
    }
    func maximum() throws -> Int {
        guard FileManager.default.isExecutableFile(atPath: ddc.binary.path) else {
            throw DimmerError.message("未找到 m1ddc 调光工具")
        }
        return try ddc.read("max")
    }
    func read() throws -> Int { try ddc.read() }
    func write(_ value: Int, duringTransfer: () throws -> Void) throws {
        try ddc.write(value, duringTransfer: duringTransfer)
    }
    func original(_ target: BrightnessTarget) throws -> ColorRamp { try ColorRamp(profile: target.profile) }
    func capture(_ target: BrightnessTarget) throws -> ColorRamp { try ColorRamp.snapshot(target.display) }
    func apply(_ ramp: ColorRamp, white: Double, to target: BrightnessTarget) throws {
        try ramp.apply(to: target.display, white: white)
    }
    func matches(_ ramp: ColorRamp, white: Double, on target: BrightnessTarget) -> Bool {
        ramp.matches(target.display, white: white)
    }
}
