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
