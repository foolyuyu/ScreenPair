import Foundation

struct Calibration: Codable, Equatable {
    let displayUUID: UUID
    let displayName: String
    let profilePath: String
    let curve: BrightnessCurve
    var level: Int

    var profileURL: URL {
        URL(fileURLWithPath: (profilePath as NSString).expandingTildeInPath).standardizedFileURL
    }

    var isValid: Bool {
        !displayName.isEmpty && !profilePath.isEmpty && curve.isValid(for: 65535) && (0...100).contains(level)
    }
}

struct BrightnessStore {
    let support: URL
    private var folder: URL { support.appendingPathComponent("ScreenPair/Brightness", isDirectory: true) }
    private func file(_ uuid: UUID) -> URL { folder.appendingPathComponent(uuid.uuidString + ".json") }

    func save(_ calibration: Calibration) throws {
        guard calibration.isValid else { throw DimmerError.message("亮度映射中的端点或档位不合法") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(calibration).write(to: file(calibration.displayUUID), options: .atomic)
    }

    func load() throws -> [UUID: Calibration] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [:] }
        var result: [UUID: Calibration] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where url.pathExtension == "json" {
            guard let uuid = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let config = try? JSONDecoder().decode(Calibration.self, from: Data(contentsOf: url)),
                  config.displayUUID == uuid, config.isValid else { continue }
            result[uuid] = config
        }
        return result
    }

    @discardableResult func migrateLegacy(level: Int) throws -> Bool {
        struct Legacy: Decodable {
            let displayUUID: UUID
            let displayName: String
            let profilePath: String
            let curve: BrightnessCurve
        }
        let url = support.appendingPathComponent("ScreenPairBrightness/calibration.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let old = try JSONDecoder().decode(Legacy.self, from: Data(contentsOf: url))
        guard !FileManager.default.fileExists(atPath: file(old.displayUUID).path) else { return false }
        try save(Calibration(displayUUID: old.displayUUID, displayName: old.displayName, profilePath: old.profilePath,
                             curve: old.curve, level: min(100, max(0, level))))
        return true
    }
}
