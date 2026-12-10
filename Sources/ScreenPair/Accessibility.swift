import AppKit
import ApplicationServices
import ScreenPairCore

func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
}

func screenWithID(_ id: CGDirectDisplayID) -> NSScreen? {
    DisplayTopology.screens.first { displayID($0) == id }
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

private func serverFrame(_ row: [String: Any], matches frame: CGRect, owner pid: pid_t) -> Bool {
    guard row[kCGWindowOwnerPID as String] as? pid_t == pid, let raw = row[kCGWindowBounds as String] as? NSDictionary,
          let bounds = CGRect(dictionaryRepresentation: raw) else { return false }
    return near(frame, bounds)
}

/// Keep the WindowServer identity when a single surface matches the selected AX window.
func serverWindowID(for frame: CGRect, pid: pid_t) -> CGWindowID? {
    let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let matches = rows.filter { serverFrame($0, matches: frame, owner: pid) }
    return matches.count == 1 ? matches[0][kCGWindowNumber as String] as? CGWindowID : nil
}

func windowIsOnScreen(_ window: AXUIElement, pid: pid_t, id: CGWindowID? = nil) -> Bool {
    guard let frame = windowFrame(window) else { return false }
    let options: CGWindowListOption = id == nil ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements]
    guard let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return false }
    if let id, let row = rows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id }) {
        return row[kCGWindowIsOnscreen as String] as? Bool == true && serverFrame(row, matches: frame, owner: pid)
    }
    // Some toolkits replace the underlying surface during a full-screen transition.
    return rows.contains { (id == nil || $0[kCGWindowIsOnscreen as String] as? Bool == true) && serverFrame($0, matches: frame, owner: pid) }
}

func hitElement(at point: CGPoint) -> AXUIElement? {
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let first = hit else { return nil }
    return first
}

enum DockDestination {
    case application(String), restore(AXUIElement?), document(URL), other
}

struct DockItem {
    let destination: DockDestination
    let frame: CGRect
    let element: AXUIElement
}

func elementURL(_ element: AXUIElement) -> URL? {
    let value = attribute(element, kAXURLAttribute)
    if let url = value as? URL { return url }
    if let text = value as? String { return URL(string: text) }
    return nil
}

private func dockItem(_ hit: AXUIElement, pid: pid_t) -> (AXUIElement, DockDestination)? {
    var node: AXUIElement? = hit
    for _ in 0..<6 {
        guard let item = node, processID(of: item) == pid else { break }
        AXUIElementSetMessagingTimeout(item, 0.025)
        switch attribute(item, kAXSubroleAttribute) as? String {
        case kAXMinimizedWindowDockItemSubrole:
            var linked = attribute(item, kAXLinkedUIElementsAttribute) as? [AXUIElement] ?? []
            if let window = elementAttribute(item, kAXWindowAttribute) { linked.append(window) }
            let windows = Set(linked.filter {
                processID(of: $0) != pid && attribute($0, kAXRoleAttribute) as? String == kAXWindowRole
            })
            return (item, .restore(windows.count == 1 ? windows.first : nil))
        case kAXApplicationDockItemSubrole:
            if let url = elementURL(item), let id = Bundle(url: url)?.bundleIdentifier { return (item, .application(id)) }
        case kAXDocumentDockItemSubrole, kAXURLDockItemSubrole, kAXFolderDockItemSubrole:
            if let url = elementURL(item) { return (item, .document(url)) }
        default: break
        }
        node = elementAttribute(item, kAXParentAttribute)
    }
    return nil
}

/// Capture the actual native control before the Dock hides or changes Spaces.
func dockItemAtPress(_ point: CGPoint, dockPID: pid_t, eventPID: pid_t) -> DockItem? {
    let scope: AXUIElement
    if eventPID == dockPID {
        scope = AXUIElementCreateApplication(dockPID)
        AXUIElementSetMessagingTimeout(scope, 0.025)
    } else {
        // A session event tap can report no target yet. Respect other applications above the Dock.
        scope = AXUIElementCreateSystemWide()
    }
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(scope, Float(point.x), Float(point.y), &hit) == .success,
          let hit, let (element, target) = dockItem(hit, pid: dockPID),
          let frame = windowFrame(element), frame.contains(point) else { return nil }
    return DockItem(destination: target, frame: frame, element: element)
}

func dockDestination(_ hit: AXUIElement) -> DockDestination? {
    guard let pid = processID(of: hit), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" else { return nil }
    return dockItem(hit, pid: pid)?.1 ?? .other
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

private struct MovableFrame {
    let frame: CGRect
    init?(_ window: AXUIElement, panels: Bool, allowMinimized: Bool = false) {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute, "AXFullScreen",
                     kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(window, names, [], &values) == .success,
              let attrs = values as? [AnyObject], attrs.count == 6,
              attrs[0] as? String == kAXWindowRole, attrs[3] as? Bool != true,
              allowMinimized || attrs[2] as? Bool != true,
              CFGetTypeID(attrs[4]) == AXValueGetTypeID(), CFGetTypeID(attrs[5]) == AXValueGetTypeID() else { return nil }
        let role = attrs[1] as? String
        if role != kAXStandardWindowSubrole {
            let panelRoles = [kAXDialogSubrole, kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole,
                              kAXSystemDialogSubrole, "AXApplicationDialog", "AXApplicationAlertDialog", kAXUnknownSubrole]
            var writable = DarwinBoolean(false)
            guard panels, role.map(panelRoles.contains) ?? true,
                  AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &writable) == .success,
                  writable.boolValue else { return nil }
        }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(attrs[4] as! AXValue, .cgPoint, &point),
              AXValueGetValue(attrs[5] as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        frame = CGRect(origin: point, size: size)
    }
}

func movable(_ window: AXUIElement, panels: Bool = false, allowMinimized: Bool = false) -> Bool {
    MovableFrame(window, panels: panels, allowMinimized: allowMinimized) != nil
}

@discardableResult func place(_ window: AXUIElement, at frame: CGRect, panels: Bool = false, allowMinimized: Bool = false) -> Bool {
    guard let current = MovableFrame(window, panels: panels, allowMinimized: allowMinimized) else { return false }
    return place(window, from: current.frame, at: frame)
}

@discardableResult func setPosition(_ window: AXUIElement, to origin: CGPoint) -> Bool {
    var point = origin
    guard let position = AXValueCreate(.cgPoint, &point) else { return false }
    return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position) == .success
}

private func place(_ window: AXUIElement, from current: CGRect, at frame: CGRect) -> Bool {
    if near(current, frame) { return true }
    var size = frame.size
    guard setPosition(window, to: frame.origin) else { return false }
    if current.size != size, let dimensions = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, dimensions)
        // A constrained resize can also adjust the origin on a smaller display.
        setPosition(window, to: frame.origin)
    }
    return true
}

final class WindowMover {
    private struct Move { let window: AXUIElement; let frame: CGRect; let display: Display; let panels: Bool; let dock: Bool }
    private var history: [Move] = []
    private let transfers = DockWindowTransfer()
    var didPlace: ((AXUIElement) -> Void)?
    var canUndo: Bool { !history.isEmpty }

    @discardableResult func move(_ window: AXUIElement, to screen: NSScreen, rescue: Bool = false,
                                 panels: Bool = false, allowMinimized: Bool = false) -> Bool {
        let target = displayInfo(screen)
        let displays = DisplayTopology.screens.map(displayInfo)
        guard let frame = MovableFrame(window, panels: panels, allowMinimized: allowMinimized)?.frame else { return false }
        guard let source = Display.containingMost(of: frame, in: displays) else {
            let moved = place(window, from: frame, at: target.centeredFrame(for: frame.size))
            if moved { didPlace?(window) }
            return moved
        }
        if source.id == target.id {
            if rescue, !Display.titleBarReachable(frame, on: displays) {
                guard place(window, from: frame, at: target.centeredFrame(for: frame.size)) else { return false }
            }
            didPlace?(window)
            return true
        }
        guard place(window, from: frame, at: target.fit(frame, from: source)) else { return false }
        didPlace?(window)
        remember(Move(window: window, frame: frame, display: source, panels: panels, dock: false))
        return true
    }

    private func remember(_ move: Move) {
        history.append(move)
        if history.count > 12 { history.removeFirst() }
    }

    func yieldRecallFocus() { transfers.yieldFocus() }
    func interruptRecalls() { transfers.interrupt() }
    func interruptRecall(of window: AXUIElement) { transfers.interrupt(window) }

    func recall(_ window: AXUIElement, to screen: NSScreen, frame: CGRect? = nil, recording: Bool = true) -> Bool {
        let accepted = transfers.start(window, on: screen, frame: frame) { [weak self] original in
            if recording, let original {
                self?.remember(Move(window: window, frame: original.frame, display: original.display, panels: true, dock: true))
            }
        }
        if accepted { didPlace?(window) }
        return accepted
    }

    func undo() {
        transfers.interrupt()
        let displays = DisplayTopology.screens.map(displayInfo)
        while let last = history.popLast() {
            guard let destination = displays.first(where: { $0.id == last.display.id }) else { continue }
            let frame = destination.restoring(last.frame, from: last.display)
            if last.dock {
                if let screen = DisplayTopology.screens.first(where: { displayInfo($0).id == destination.id }),
                   recall(last.window, to: screen, frame: frame, recording: false) { return }
            } else if place(last.window, at: frame, panels: last.panels) { didPlace?(last.window); return }
        }
    }
}
