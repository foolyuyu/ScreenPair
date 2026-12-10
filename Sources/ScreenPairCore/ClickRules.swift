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
    public mutating func track(_ point: CGPoint, controlFrame: CGRect? = nil) {
        if let frame = controlFrame {
            if !frame.contains(start) || !frame.contains(point) { dragged = true }
            return
        }
        if hypot(point.x - start.x, point.y - start.y) >= 6 { dragged = true }
    }
    public func qualifies(at point: CGPoint, modified: Bool, controlFrame: CGRect? = nil) -> Bool {
        guard !modified, !dragged else { return false }
        if let frame = controlFrame { return frame.contains(start) && frame.contains(point) }
        return hypot(point.x - start.x, point.y - start.y) < 6
    }
}
