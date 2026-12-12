import Foundation

struct BrightnessCurve: Codable, Equatable {
    enum Mode: String, Codable { case split, software }
    static let defaultLowWhite = 0.20
    let maximumHardware: Int
    let lowWhite: Double
    let highWhite: Double
    // A missing mode identifies a calibration from before the ranges split.
    var mode: Mode? = .split

    func isValid(for maximum: Int?) -> Bool {
        guard (0...65535).contains(maximumHardware), lowWhite.isFinite, highWhite.isFinite,
              lowWhite > 0, lowWhite <= highWhite, highWhite <= 1 else { return false }
        if mode == .software { return lowWhite < highWhite }
        return maximum.map { maximumHardware <= $0 } ?? false
    }

    static func softwareDefault(maximum: Int?) -> Self {
        Self(maximumHardware: maximum ?? 0, lowWhite: defaultLowWhite, highWhite: 1, mode: .software)
    }

    func nearestLevel(forWhite white: Double) -> Int {
        (0...100).min { abs(output(at: $0).white - white) < abs(output(at: $1).white - white) } ?? 100
    }

    struct Output: Equatable {
        // nil leaves the physical setting under the user's control. Zero is
        // an actual DDC command, and must not stand in for "leave it alone".
        let hardware: Int?
        let white: Double
    }

    // End the software range on a keyboard stop. A press must never
    // change both the transfer table and the panel's backlight.
    var crossover: Int {
        if mode == .software { return 100 }
        guard lowWhite != highWhite else { return 0 }
        let hardwareSteps = min(8, max(0, maximumHardware))
        return BrightnessStep.grid[16 - hardwareSteps]
    }

    // The previous scale ran both controls over the whole range. On the
    // first launch after updating, this is not a turn of the physical dial.
    func previousHardware(at level: Int) -> Int {
        guard level > 0, maximumHardware > 0 else { return 0 }
        return max(1, Int((Double(maximumHardware) * (Double(level) / 100)).rounded()))
    }

    func output(at level: Int) -> Output {
        let level = min(100, max(0, level))
        let pivot = crossover
        if level <= pivot {
            let white = level == pivot ? highWhite : lowWhite * pow(highWhite / lowWhite, Double(level) / Double(pivot))
            return Output(hardware: mode == .software ? nil : 0, white: white)
        }
        let progress = Double(level - pivot) / Double(100 - pivot)
        return Output(hardware: max(1, Int((Double(maximumHardware) * progress).rounded())), white: highWhite)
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
