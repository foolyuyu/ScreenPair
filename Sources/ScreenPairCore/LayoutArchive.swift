import CoreGraphics
import CryptoKit
import Foundation

public struct WindowSignature: Codable, Hashable {
    public let bundle: String
    public let title: String
    /// Zero-based position among AX standard windows. Older files omitted this field.
    public let ordinal: Int?
    private static let emptyTitle = WindowSignature(bundle: "", title: nil).title
    fileprivate var hasTitle: Bool { title != Self.emptyTitle }

    public init(bundle: String, title: String?, ordinal: Int = 0) {
        self.bundle = bundle
        self.title = SHA256.hash(data: Data((title ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
        self.ordinal = ordinal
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
    public var placement: WindowPlacement { WindowPlacement(frame: frame, display: screen.display) }
}

/// The last extended layout of each display set, kept across restarts of ScreenPair,
/// apps and the Mac. A window is only matched when the match is unique.
public struct LayoutArchive: Codable, Equatable {
    public static let lifetime: TimeInterval = 30 * 24 * 3600
    private var version = 1
    private var desktops: [String: [ArchivedWindow]] = [:]

    public init() {}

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

    /// Keep just this app's earlier records while a newly seen AX window awaits
    /// its creation event. Its first sample must never become its own restore target.
    public func baseline(for bundle: String, on displays: [Display]) -> LayoutArchive {
        var result = LayoutArchive()
        let key = Self.key(displays)
        if let records = desktops[key] {
            result.desktops[key] = records.filter { $0.signature.bundle == bundle }
        }
        return result
    }

    /// Merge the observed windows. A closed document or an unavailable sibling keeps
    /// its last placement. An AX window whose title changed can retire its old signature.
    @discardableResult
    public mutating func record(_ windows: [(WindowSignature, WindowPlacement)], on displays: [Display],
                                at now: Date, replacing previous: [WindowSignature] = []) -> Bool {
        guard Set(displays.map(\.id)).count > 1 else { return false }
        var changed = false
        let key = Self.key(displays)
        var remaining = desktops[key] ?? []
        for signature in previous {
            let matches = remaining.indices.filter { remaining[$0].signature == signature }
            if matches.count == 1 {
                remaining.remove(at: matches[0])
                changed = true
            }
        }
        var updated: [ArchivedWindow] = []
        let known = Set(remaining.map(\.signature))
        // Reserve exact slots before consuming same-title records with a changed
        // ordinal (including duplicate-title records from a pre-ordinal file).
        let ordered = windows.filter { known.contains($0.0) } + windows.filter { !known.contains($0.0) }
        for (signature, placement) in ordered {
            let screen = ArchivedWindow.Screen(id: placement.display.id, frame: placement.display.frame, usable: placement.display.usable)
            let candidates = remaining.indices.filter {
                let other = remaining[$0].signature
                return other.bundle == signature.bundle && other.title == signature.title
            }
            let index = candidates.first { remaining[$0].signature == signature }
                ?? candidates.first
            let old = index.map { remaining.remove(at: $0) }
            let unchanged = old?.signature == signature && old?.frame == placement.frame && old?.screen == screen
            if !unchanged { changed = true }
            updated.append(ArchivedWindow(signature: signature, frame: placement.frame, screen: screen, seen: now))
        }
        let entries = (remaining + updated).sorted {
            ($0.signature.bundle, $0.signature.title, $0.signature.ordinal ?? -1, $0.frame.minX, $0.frame.minY) <
            ($1.signature.bundle, $1.signature.title, $1.signature.ordinal ?? -1, $1.frame.minX, $1.frame.minY)
        }
        desktops[key] = entries.isEmpty ? nil : entries
        return prune(at: now) || changed
    }

    @discardableResult
    public mutating func prune(at now: Date) -> Bool {
        let before = desktops
        for key in Array(desktops.keys) {
            let kept = desktops[key]?.filter { now.timeIntervalSince($0.seen) < Self.lifetime } ?? []
            desktops[key] = kept.isEmpty ? nil : kept
        }
        return before != desktops
    }

    /// Include every current standard window, even if only one is eligible to move.
    public func matches<ID: Hashable>(for windows: [ID: WindowSignature], on displays: [Display],
                                      at now: Date) -> [ID: ArchivedWindow] {
        let entries = (desktops[Self.key(displays)] ?? []).filter { now.timeIntervalSince($0.seen) < Self.lifetime }
        var result: [ID: ArchivedWindow] = [:]
        for (bundle, current) in Dictionary(grouping: windows, by: { $0.value.bundle }) {
            let records = entries.filter { $0.signature.bundle == bundle }
            for (id, signature) in current {
                let sameTitle = signature.hasTitle ? records.filter { $0.signature.title == signature.title } : []
                if sameTitle.count == 1, current.filter({ $0.value.title == signature.title }).count == 1 {
                    result[id] = sameTitle[0]
                } else if sameTitle.isEmpty, current.count == 1, records.count == 1,
                          records[0].signature.ordinal == nil || records[0].signature.ordinal == signature.ordinal {
                    result[id] = records[0]
                }
            }
        }
        return result
    }

    public func places<ID>(for windows: [ID: WindowSignature], on displays: [Display], at now: Date = Date()) -> [ID: CGRect] {
        matches(for: windows, on: displays, at: now).compactMapValues { record in
            displays.first { $0.id == record.screen.id }?.restoring(record.frame, from: record.placement.display)
        }
    }
}
