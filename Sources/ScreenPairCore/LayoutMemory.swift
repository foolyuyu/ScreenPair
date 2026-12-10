import CoreGraphics
import Foundation

public struct WindowPlacement {
    public let frame: CGRect
    public let display: Display
    public init(frame: CGRect, display: Display) { self.frame = frame; self.display = display }
}

/// Session-local observations. IDs, bounds and display UUIDs are sufficient; no titles or pixels.
public struct LayoutMemory<WindowID: Hashable> {
    private var connected: Set<String> = []
    private var recent: [WindowID: WindowPlacement] = [:]
    private var saved: [Set<String>: [WindowID: WindowPlacement]] = [:]
    private var pending: [WindowID: WindowPlacement] = [:]

    public private(set) var awaitingArchive = false
    private var claimed = Set<WindowID>()

    public init() {}
    public var hasPendingMoves: Bool { !pending.isEmpty }
    public func isPending(_ key: WindowID) -> Bool { pending[key] != nil }

    public var trackedWindows: Set<WindowID> {
        var ids = Set(recent.keys)
        ids.formUnion(pending.keys)
        for snapshot in saved.values { ids.formUnion(snapshot.keys) }
        return ids
    }

    /// On removal, freeze both the departing display and its companions. Only a return to
    /// that display set consumes the snapshot. In-between arrangements stay independent.
    public mutating func observe(displays: [Display], windows: [WindowID: WindowPlacement],
                                 settled: Bool, unavailable: Set<WindowID> = [],
                                 archived: [WindowID: WindowPlacement] = [:], archiveComplete: Bool = true) -> [WindowID: CGRect] {
        let present = Set(displays.map(\.id))
        guard !present.isEmpty else { return [:] }
        if present != connected {
            if connected.count > 1, !connected.subtracting(present).isEmpty, !recent.isEmpty || !pending.isEmpty {
                saved[connected] = recent.merging(pending) { _, original in original }
            }
            let isReturn = !present.subtracting(connected).isEmpty
            pending = isReturn ? saved.removeValue(forKey: present) ?? [:] : [:]
            awaitingArchive = !connected.isEmpty && isReturn && present.count > 1
            claimed.removeAll()
            connected = present
            recent = [:]
        }
        guard settled, connected.count > 1 else { return [:] }
        if awaitingArchive {
            pending.merge(archived.filter { !claimed.contains($0.key) }) { original, _ in original }
            // A busy app may need another enumeration. Keep identity matches and
            // intervening user claims ahead of those later archive results as well.
            if archiveComplete {
                awaitingArchive = false
                claimed.removeAll()
            } else { claimed.formUnion(pending.keys) }
        }
        var moves: [WindowID: CGRect] = [:]
        for (key, original) in pending {
            guard !unavailable.contains(key), let current = windows[key],
                  let screen = displays.first(where: { $0.id == original.display.id }) else { continue }
            let restored = screen.restoring(original.frame, from: original.display)
            if near(current.frame, restored) { pending.removeValue(forKey: key) }
            else { moves[key] = restored }
        }
        for (key, placement) in windows where recent[key] == nil || !unavailable.contains(key) {
            recent[key] = placement
        }
        return moves
    }

    /// An individual AX move/resize must not consume another app's pending reconnect.
    public mutating func record(_ placement: WindowPlacement, for key: WindowID) {
        guard connected.count > 1, connected.contains(placement.display.id), !isPending(key) else { return }
        recent[key] = placement
    }

    public mutating func deferPlacement(_ placement: WindowPlacement, for key: WindowID) {
        pending[key] = placement
    }

    public mutating func finish(_ key: WindowID) {
        if awaitingArchive { claimed.insert(key) }
        pending.removeValue(forKey: key)
    }

    public mutating func forget(where matches: (WindowID) -> Bool) {
        claimed = claimed.filter { !matches($0) }
        pending = pending.filter { !matches($0.key) }
        recent = recent.filter { !matches($0.key) }
        for topology in Array(saved.keys) {
            saved[topology] = saved[topology]?.filter { !matches($0.key) }
        }
    }
}
