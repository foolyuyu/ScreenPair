import AppKit
import ApplicationServices
import ScreenPairCore

func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
}

func displayInfo(_ screen: NSScreen) -> Display {
    let id = displayID(screen)
    let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
    let name = uuid.map { CFUUIDCreateString(nil, $0) as String } ?? "session-display-\(id)"
    let bounds = CGDisplayBounds(id)
    let frame = screen.frame
    let visible = screen.visibleFrame
    let usable = CGRect(x: bounds.minX + visible.minX - frame.minX,
                        y: bounds.minY + frame.maxY - visible.maxY,
                        width: visible.width, height: visible.height)
    return Display(id: name, frame: bounds, usable: usable)
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result
}

func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

func windowFrame(_ window: AXUIElement) -> CGRect? {
    var point = CGPoint.zero, size = CGSize.zero
    guard let p = attribute(window, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
          let s = attribute(window, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &point),
          AXValueGetValue(s as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: point, size: size)
}

func hitElement(at point: CGPoint) -> AXUIElement? {
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let first = hit else { return nil }
    return first
}

enum DockDestination {
    case application(String), restore, document(URL), other
}

func elementURL(_ element: AXUIElement) -> URL? {
    let value = attribute(element, kAXURLAttribute)
    if let url = value as? URL { return url }
    if let text = value as? String { return URL(string: text) }
    return nil
}

func dockDestination(_ hit: AXUIElement) -> DockDestination? {
    guard let pid = processID(of: hit),
          NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" else { return nil }
    var current: AXUIElement? = hit
    for _ in 0..<6 {
        guard let node = current else { break }
        switch attribute(node, kAXSubroleAttribute) as? String {
        case kAXMinimizedWindowDockItemSubrole: return .restore
        case kAXApplicationDockItemSubrole:
            if let url = elementURL(node), let bundle = Bundle(url: url)?.bundleIdentifier { return .application(bundle) }
        case kAXDocumentDockItemSubrole, kAXURLDockItemSubrole, kAXFolderDockItemSubrole:
            if let url = elementURL(node) { return .document(url) }
        default: break
        }
        current = elementAttribute(node, kAXParentAttribute)
    }
    return .other
}

func processID(of element: AXUIElement) -> pid_t? {
    var pid: pid_t = 0
    return AXUIElementGetPid(element, &pid) == .success ? pid : nil
}

func applicationElement(_ pid: pid_t) -> AXUIElement {
    let element = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(element, 0.18)
    return element
}

func movable(_ window: AXUIElement, panels: Bool = false) -> Bool {
    let role = attribute(window, kAXSubroleAttribute) as? String
    // The AX wire values work on older SDKs that do not declare the two application-dialog constants.
    let panelRoles = [kAXDialogSubrole, kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole, kAXSystemDialogSubrole,
                      "AXApplicationDialog", "AXApplicationAlertDialog"]
    let customWindow = panels && (role == nil || role == kAXUnknownSubrole) && attribute(window, kAXRoleAttribute) as? String == kAXWindowRole
    let movablePanel = panels && (customWindow || panelRoles.contains(role ?? ""))
    if movablePanel {
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &writable) == .success,
              writable.boolValue else { return false }
    }
    return WindowEligibility.shouldMove(
        standard: role == kAXStandardWindowSubrole || movablePanel,
        minimized: attribute(window, kAXMinimizedAttribute) as? Bool == true,
        fullscreen: attribute(window, "AXFullScreen") as? Bool == true,
        isOrigin: false
    )
}

@discardableResult func place(_ window: AXUIElement, at frame: CGRect, panels: Bool = false) -> Bool {
    guard movable(window, panels: panels), let current = windowFrame(window) else { return false }
    if near(current, frame) { return true }
    var point = frame.origin
    var size = frame.size
    guard let position = AXValueCreate(.cgPoint, &point),
          AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position) == .success else { return false }
    if current.size != size, let dimensions = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, dimensions)
        // A constrained resize can also adjust the origin on a smaller display.
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
    }
    return true
}

final class WindowMover {
    private struct Move { let window: AXUIElement; let frame: CGRect; let display: Display; let panels: Bool }
    private var history: [Move] = []
    var didPlace: ((AXUIElement) -> Void)?
    var canUndo: Bool { !history.isEmpty }

    @discardableResult func move(_ window: AXUIElement, to screen: NSScreen, rescue: Bool = false, panels: Bool = false) -> Bool {
        let target = displayInfo(screen)
        let displays = NSScreen.screens.map(displayInfo)
        guard movable(window, panels: panels), let frame = windowFrame(window) else { return false }
        guard let source = Display.containingMost(of: frame, in: displays) else {
            let moved = place(window, at: target.centeredFrame(for: frame.size), panels: panels)
            if moved { didPlace?(window) }
            return moved
        }
        if source.id == target.id {
            if rescue, !Display.titleBarReachable(frame, on: displays) {
                guard place(window, at: target.centeredFrame(for: frame.size), panels: panels) else { return false }
            }
            didPlace?(window)
            return true
        }
        guard place(window, at: target.fit(frame, from: source), panels: panels) else { return false }
        didPlace?(window)
        history.append(Move(window: window, frame: frame, display: source, panels: panels))
        if history.count > 12 { history.removeFirst() }
        return true
    }

    func undo() {
        let displays = NSScreen.screens.map(displayInfo)
        while let last = history.popLast() {
            guard let destination = displays.first(where: { $0.id == last.display.id }) else { continue }
            if place(last.window, at: destination.restoring(last.frame, from: last.display), panels: last.panels) { didPlace?(last.window); return }
        }
    }
}
