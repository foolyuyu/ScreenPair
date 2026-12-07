import CoreGraphics
import Foundation

/// Frame and usable area must belong to the same coordinate system as the window.
public struct Display: Equatable {
    public let id: String
    public let frame: CGRect
    public let usable: CGRect

    public init(id: String, frame: CGRect, usable: CGRect) {
        self.id = id
        self.frame = frame
        self.usable = usable
    }

    public static func containingMost(of window: CGRect, in screens: [Display]) -> Display? {
        var result: Display?
        var largestArea: CGFloat = 0
        for screen in screens {
            let intersection = screen.frame.intersection(window)
            guard !intersection.isEmpty else { continue }
            let area = intersection.width * intersection.height
            if area > largestArea {
                largestArea = area
                result = screen
            }
        }
        return result
    }

    public func centeredFrame(for size: CGSize) -> CGRect {
        let fitted = CGSize(width: min(size.width, usable.width), height: min(size.height, usable.height))
        return CGRect(x: (usable.midX - fitted.width / 2).rounded(), y: (usable.midY - fitted.height / 2).rounded(),
                      width: fitted.width, height: fitted.height)
    }

    /// AX window coordinates start at the upper left.
    public static func titleBarReachable(_ window: CGRect, on displays: [Display]) -> Bool {
        let bar = CGRect(x: window.minX, y: window.minY, width: window.width, height: min(28, window.height))
        return displays.contains { display in
            let visible = bar.intersection(display.usable)
            return !visible.isEmpty && visible.width >= min(48, bar.width) && visible.height >= min(10, bar.height)
        }
    }

    /// Preserve intentional overhangs and spanning windows on an unchanged desktop.
    public func restoring(_ window: CGRect, from original: Display) -> CGRect {
        let dx = frame.minX - original.frame.minX
        let dy = frame.minY - original.frame.minY
        if frame.size == original.frame.size, usable == original.usable.offsetBy(dx: dx, dy: dy) {
            return window.offsetBy(dx: dx, dy: dy)
        }
        return fit(window, from: original)
    }

    /// Retain the previous placement along each axis. Only reduce an oversized window.
    public func fit(_ window: CGRect, from source: Display) -> CGRect {
        let size = CGSize(width: min(window.width, usable.width), height: min(window.height, usable.height))
        func offset(_ position: CGFloat, _ start: CGFloat, _ oldRoom: CGFloat, _ room: CGFloat) -> CGFloat {
            guard oldRoom > 0 else { return 0 }
            return (min(1, max(0, (position - start) / oldRoom)) * max(0, room)).rounded()
        }
        return CGRect(x: usable.minX + offset(window.minX, source.usable.minX, source.usable.width - window.width, usable.width - size.width),
                      y: usable.minY + offset(window.minY, source.usable.minY, source.usable.height - window.height, usable.height - size.height),
                      width: size.width, height: size.height)
    }
}

public func topDownRect(_ rect: CGRect, height: CGFloat) -> CGRect {
    CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
}

public func clippedSelection(from start: CGPoint, to end: CGPoint, bounds: CGRect) -> CGRect? {
    let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                      width: abs(start.x - end.x), height: abs(start.y - end.y)).intersection(bounds)
    return rect.isEmpty ? nil : rect
}

public func previewFrame(in visible: CGRect, image: CGSize) -> CGRect {
    let scale = min(182 / max(1, image.width), 116 / max(1, image.height))
    let size = CGSize(width: max(12, (image.width * scale).rounded()) + 8, height: max(12, (image.height * scale).rounded()) + 8)
    return CGRect(x: visible.maxX - size.width - 18, y: visible.minY + 16, width: size.width, height: size.height)
}

public func near(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 2) -> Bool {
    abs(lhs.minX - rhs.minX) <= tolerance && abs(lhs.minY - rhs.minY) <= tolerance &&
        abs(lhs.width - rhs.width) <= tolerance && abs(lhs.height - rhs.height) <= tolerance
}
