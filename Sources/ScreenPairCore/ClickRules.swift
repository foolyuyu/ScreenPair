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
    public private(set) var last: UInt32?
    public init() {}
    public mutating func remember(_ display: UInt32) { last = display }
    public mutating func reconcile(_ available: [UInt32]) {
        if let last, !available.contains(last) { self.last = nil }
    }
    public func target(available: [UInt32], tracking: UInt32? = nil, pointer: UInt32?) -> UInt32? {
        [tracking, last, pointer].compactMap { $0 }.first(where: available.contains) ?? available.first
    }
}
