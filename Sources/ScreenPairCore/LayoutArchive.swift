import CoreGraphics
import CryptoKit
import Foundation

/// A window as it can be recognized after its app or the Mac restarts. The title is
/// kept only as a SHA-256 digest.
public struct WindowSignature: Codable, Hashable {
    public let bundle: String
    public let title: String

    public init(bundle: String, title: String?) {
        self.bundle = bundle
        self.title = SHA256.hash(data: Data((title ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct ArchivedWindow: Codable, Equatable {
    public struct Screen: Codable, Equatable {
        public let id: String
        public let frame: CGRect
        public let usable: CGRect
        var display: Display { Display(id: id, frame: frame, usable: usable) }
    }

    public let signature: WindowSignature
    public let frame: CGRect
    public let screen: Screen
    public let seen: Date
}

/// The last extended layout of each display set, kept across restarts of ScreenPair,
/// apps and the Mac. A window is only matched when the match is unique.
public struct LayoutArchive: Codable, Equatable {
    public static let lifetime: TimeInterval = 30 * 24 * 3600
    private var version = 1
    private var desktops: [String: [ArchivedWindow]] = [:]

    public init() {}

    /// A missing, unreadable or newer file starts an empty archive.
    public init(data: Data?) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data, let archive = try? decoder.decode(LayoutArchive.self, from: data), archive.version == 1 else { return }
        self = archive
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(self)
    }

    public static func key(_ displays: [Display]) -> String { displays.map(\.id).sorted().joined(separator: "|") }

    public func hasLayout(for displays: [Display]) -> Bool { !(desktops[Self.key(displays)] ?? []).isEmpty }

    /// Replaces what is known about each app that has windows now. Apps that are closed
    /// keep their last layout until they have not been seen for 30 days.
    @discardableResult
    public mutating func record(_ windows: [(WindowSignature, WindowPlacement)], on displays: [Display], at now: Date) -> Bool {
        let before = self
        let key = Self.key(displays)
        let present = Set(windows.map(\.0.bundle))
        var entries = (desktops[key] ?? []).filter { !present.contains($0.signature.bundle) }
        for (signature, placement) in windows {
            let screen = ArchivedWindow.Screen(id: placement.display.id, frame: placement.display.frame, usable: placement.display.usable)
            // Refresh an unchanged entry's date at most daily so idle desktops cause no writes.
            let old = before.desktops[key]?.first { $0.signature == signature && $0.frame == placement.frame && $0.screen == screen }
            let seen = old.map { now.timeIntervalSince($0.seen) < 24 * 3600 ? $0.seen : now } ?? now
            entries.append(ArchivedWindow(signature: signature, frame: placement.frame, screen: screen, seen: seen))
        }
        // A stable order keeps an unchanged layout equal to the saved one.
        desktops[key] = entries.sorted {
            ($0.signature.bundle, $0.signature.title, $0.frame.minX, $0.frame.minY) <
                ($1.signature.bundle, $1.signature.title, $1.frame.minX, $1.frame.minY)
        }
        prune(at: now)
        return self != before
    }

    public mutating func prune(at now: Date) {
        for key in Array(desktops.keys) {
            let kept = desktops[key]?.filter { now.timeIntervalSince($0.seen) < Self.lifetime } ?? []
            desktops[key] = kept.isEmpty ? nil : kept
        }
    }

    /// `windows` lists every current standard window of the apps concerned. A window gets
    /// a place when exactly one current window and one record share its title, or when
    /// its app has exactly one window now and one record.
    public func places<ID: Hashable>(for windows: [ID: WindowSignature], on displays: [Display]) -> [ID: CGRect] {
        let entries = desktops[Self.key(displays)] ?? []
        var result: [ID: CGRect] = [:]
        let byBundle = Dictionary(grouping: windows, by: { $0.value.bundle })
        for (bundle, current) in byBundle {
            let records = entries.filter { $0.signature.bundle == bundle }
            for (id, signature) in current {
                let sameTitle = records.filter { $0.signature == signature }
                let record: ArchivedWindow?
                if sameTitle.count == 1, current.filter({ $0.value == signature }).count == 1 { record = sameTitle[0] }
                else if sameTitle.isEmpty, current.count == 1, records.count == 1 { record = records[0] }
                else { record = nil }
                guard let record, let screen = displays.first(where: { $0.id == record.screen.id }) else { continue }
                result[id] = screen.restoring(record.frame, from: record.screen.display)
            }
        }
        return result
    }
}
