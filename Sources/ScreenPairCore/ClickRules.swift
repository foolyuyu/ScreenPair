import CoreGraphics
import Foundation

public enum WindowEligibility {
    public static func shouldMove(standard: Bool, minimized: Bool, fullscreen: Bool,
                                  isOrigin: Bool) -> Bool {
        standard && !minimized && !fullscreen && !isOrigin
    }
}

public struct ClickGesture {
    private let start: CGPoint
    public private(set) var dragged = false
    public init(at point: CGPoint) { start = point }
    public mutating func track(_ point: CGPoint) {
        if hypot(point.x - start.x, point.y - start.y) >= 6 { dragged = true }
    }
    public func qualifies(at point: CGPoint, modified: Bool) -> Bool {
        !modified && !dragged && hypot(point.x - start.x, point.y - start.y) < 6
    }
}

/// A click outlives pointer motion. A command binds its display once, before any async work.
public struct ClickDisplayMemory {
    public var last: UInt32? { clicks.last?.display }
    private var clicks: [(display: UInt32, time: TimeInterval)] = []
    public init() {}

    public mutating func remember(_ display: UInt32, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // Menu tracking and global input can report the same action in either order.
        let index = clicks.firstIndex { $0.time > time } ?? clicks.endIndex
        clicks.insert((display, time), at: index)
        if clicks.count > 32 { clicks.removeFirst() }
    }

    public mutating func reconcile(_ available: [UInt32]) {
        // After unplugging the operation screen, start from the pointer on the remaining desktop.
        if let last = clicks.last, !available.contains(last.display) { clicks.removeAll() }
        else { clicks.removeAll { !available.contains($0.display) } }
    }

    public func target(available: [UInt32], tracking: UInt32? = nil, pointer: UInt32?,
                       at time: TimeInterval = .infinity) -> UInt32? {
        let last = clicks.last { $0.time <= time }?.display
        return [tracking, last, pointer].compactMap { $0 }.first(where: available.contains) ?? available.first
    }
}
