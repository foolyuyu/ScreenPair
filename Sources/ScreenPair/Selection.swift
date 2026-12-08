import AppKit
import ScreenPairCore

final class SelectionPanel: NSPanel {
    var onFocusLost: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func resignKey() { super.resignKey(); onFocusLost?() }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class SelectionView: NSView {
    var screenID: CGDirectDisplayID = 0
    var done: ((Target?, Bool) -> Void)?
    var anchor: CGPoint?
    var area: CGRect?
    var choosingWindow = false
    var hoveredID: CGWindowID?
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: choosingWindow ? .pointingHand : .crosshair)
    }
    override func rightMouseDown(with event: NSEvent) { done?(nil, false) }

    override func mouseDown(with event: NSEvent) {
        if choosingWindow { hoverWindow(event.locationInWindow); return }
        anchor = convert(event.locationInWindow, from: nil)
        area = nil
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let point = convert(event.locationInWindow, from: nil)
        area = clippedSelection(from: anchor, to: point, bounds: bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        if choosingWindow { hoverWindow(event.locationInWindow) }
        else { mouseDragged(with: event) }
        guard let area, !area.isEmpty, !choosingWindow || hoveredID != nil else { anchor = nil; return }
        done?(Target(id: screenID, area: topDownRect(area, height: bounds.height),
                     window: choosingWindow ? hoveredID : nil), event.modifierFlags.contains(.control))
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { done?(nil, false); return }
        guard event.keyCode == 49, !event.isARepeat, anchor == nil else { return }
        choosingWindow.toggle()
        area = nil
        if choosingWindow, let point = window?.mouseLocationOutsideOfEventStream { hoverWindow(point) }
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }
    override func mouseMoved(with event: NSEvent) {
        if choosingWindow { hoverWindow(event.locationInWindow) }
    }
    func hoverWindow(_ point: CGPoint) {
        guard bounds.contains(point) else { hoveredID = nil; area = nil; needsDisplay = true; return }
        let display = CGDisplayBounds(screenID)
        let global = CGPoint(x: display.minX + point.x, y: display.minY + bounds.height - point.y)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        hoveredID = nil
        area = nil
        for w in windows ?? [] {
            guard w[kCGWindowLayer as String] as? Int == 0,
                  w[kCGWindowOwnerPID as String] as? Int != Int(getpid()),
                  let id = w[kCGWindowNumber as String] as? UInt32,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: dict),
                  frame.contains(global) else { continue }
            let visible = frame.intersection(display).offsetBy(dx: -display.minX, dy: -display.minY)
            area = topDownRect(visible, height: bounds.height)
            hoveredID = id
            break
        }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.17).setFill()
        dirtyRect.fill(using: .copy)
        if anchor == nil {
            let hint = choosingWindow ? "点按窗口截图  ·  空格返回框选  ·  Esc 取消" : "拖动框选  ·  空格选窗口  ·  Esc 取消"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white
            ]
            let text = NSAttributedString(string: hint, attributes: attributes)
            let size = text.size()
            let origin = CGPoint(x: (bounds.width - size.width) / 2, y: bounds.maxY - 56)
            let badge = CGRect(origin: origin, size: size).insetBy(dx: -12, dy: -6)
            NSColor.black.withAlphaComponent(0.78).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 8, yRadius: 8).fill()
            text.draw(at: origin)
        }
        guard let area, !area.isEmpty else { return }
        // Keep the highlight hit-testable when the user clicks a window.
        NSColor.black.withAlphaComponent(0.01).setFill()
        area.fill(using: .copy)
        NSColor.white.setStroke()
        NSBezierPath(rect: area.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}

@MainActor func select(on screen: NSScreen, present: (NSPanel) -> Void, completion: @escaping (Target?, Bool) -> Void) -> SelectionPanel {
    let local = CGRect(origin: .zero, size: screen.frame.size)
    let panel = SelectionPanel(contentRect: local, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: true, screen: screen)
    panel.level = .screenSaver
    panel.animationBehavior = .none
    panel.hidesOnDeactivate = false
    panel.hasShadow = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    let view = SelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
    view.screenID = displayID(screen)
    view.done = completion
    panel.contentView = view
    panel.setFrame(screen.frame, display: false)
    panel.acceptsMouseMovedEvents = true
    present(panel)
    panel.makeFirstResponder(view)
    panel.invalidateCursorRects(for: view)
    panel.onFocusLost = { completion(nil, false) }
    return panel
}
