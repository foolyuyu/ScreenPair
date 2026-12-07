import Foundation

struct BrightnessCurve: Codable {
    let maximumHardware: Int
    let lowWhite: Double
    let highWhite: Double

    func isValid(for maximum: Int) -> Bool {
        (1...65535).contains(maximumHardware) && maximumHardware <= maximum &&
            lowWhite.isFinite && highWhite.isFinite && lowWhite > 0 &&
            lowWhite <= highWhite && highWhite <= 1
    }

    struct Output: Equatable {
        let hardware: Int
        let white: Double
    }

    func output(at level: Int) -> Output {
        let t = Double(min(100, max(0, level))) / 100
        let hardware = t == 0 ? 0 : max(1, Int((Double(maximumHardware) * t).rounded()))
        // Equal steps change digital white by equal ratios. The panel's backlight
        // runs through the calibrated hardware range in parallel.
        return Output(hardware: hardware, white: lowWhite * pow(highWhite / lowWhite, t))
    }
}

struct Calibration: Decodable {
    let displayUUID: UUID
    let displayName: String
    let profilePath: String
    let curve: BrightnessCurve

    var profileURL: URL {
        URL(fileURLWithPath: (profilePath as NSString).expandingTildeInPath).standardizedFileURL
    }

    static func load() throws -> Calibration {
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: false)
        let url = folder.appendingPathComponent("ScreenPairBrightness/calibration.json")
        let calibration = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard !calibration.displayName.isEmpty, calibration.curve.isValid(for: 65535) else {
            throw DimmerError.message("亮度校准中的端点不合法")
        }
        return calibration
    }
}

enum DimmerError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

/// A physical menu edits the same VCP register used to set the backlight. Anchor
/// each gesture at the last confirmed write and treat a run of OSD edits as one
/// input. Once settled, write its mapped output exactly once.
struct PhysicalDial {
    enum Action: Equatable { case idle, tracking(Int), apply(Int) }
    private var lastRaw: Int?
    private var changedAt: TimeInterval = 0

    mutating func reset() { lastRaw = nil }

    mutating func observe(_ raw: Int, expected: Int, level: Int, panelMaximum: Int, now: TimeInterval) -> Action {
        guard raw != expected, (0...panelMaximum).contains(raw) else { reset(); return .idle }
        let target: Int
        if raw > expected {
            let fraction = Double(raw - expected) / Double(panelMaximum - expected)
            target = min(100, level + max(1, Int((Double(100 - level) * fraction).rounded())))
        } else {
            let fraction = Double(expected - raw) / Double(expected)
            target = max(0, level - max(1, Int((Double(level) * fraction).rounded())))
        }
        if lastRaw != raw {
            lastRaw = raw
            changedAt = now
        }
        if now - changedAt < 0.55 { return .tracking(target) }
        reset()
        return .apply(target)
    }
}
