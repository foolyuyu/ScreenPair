import AppKit
import ScreenPairCore

/// A Dock tile names an application bundle. Its visible windows may belong to an
/// embedded helper instead of the process that owns the tile.
struct DockApplication {
    let root: NSRunningApplication

    init?(bundle: String) {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        if let active = apps.first(where: { $0.isActive }) { root = active }
        else if apps.count == 1 { root = apps[0] }
        else { return nil }
    }

    static func contains(helper: URL, in root: URL) -> Bool {
        let contents = root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("Contents").pathComponents
        let path = helper.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return path.count > contents.count && path.starts(with: contents)
    }

    private func owns(_ app: NSRunningApplication) -> Bool {
        if app.processIdentifier == root.processIdentifier { return true }
        guard app.activationPolicy != .regular, let url = app.bundleURL, let rootURL = root.bundleURL else { return false }
        return Self.contains(helper: url, in: rootURL)
    }

    var isFrontmost: Bool {
        root.isActive || NSWorkspace.shared.frontmostApplication.map(owns) == true
    }

    static func hasUsableSurface(_ frame: CGRect, subrole: String?) -> Bool {
        guard frame.width > 1, frame.height > 1 else { return false }
        return subrole != kAXUnknownSubrole || (frame.width >= 32 && frame.height >= 32)
    }

    private static func candidate(_ window: AXUIElement, pid: pid_t) -> Bool {
        guard processID(of: window) == pid, attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              let frame = windowFrame(window),
              hasUsableSurface(frame, subrole: attribute(window, kAXSubroleAttribute) as? String) else { return false }
        return attribute(window, "AXFullScreen") as? Bool == true || movable(window, panels: true, allowMinimized: true)
    }

    func selectedWindow(onlyIfUnique: Bool = false) -> AXUIElement? {
        var candidates = Set<AXUIElement>()
        func preferred(in app: NSRunningApplication) -> AXUIElement? {
            let pid = app.processIdentifier, element = applicationElement(pid)
            for key in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                guard let window = elementAttribute(element, key), Self.candidate(window, pid: pid) else { continue }
                if !onlyIfUnique { return window }
                candidates.insert(window)
            }
            let windows = attribute(element, kAXWindowsAttribute) as? [AXUIElement] ?? []
            candidates.formUnion(windows.filter { Self.candidate($0, pid: pid) })
            return nil
        }
        if let focused = preferred(in: root) { return focused }
        var preferredHelpers = Set<AXUIElement>()
        for helper in NSWorkspace.shared.runningApplications where helper.processIdentifier != root.processIdentifier && owns(helper) {
            if let w = preferred(in: helper) { preferredHelpers.insert(w) }
        }
        candidates.formUnion(preferredHelpers)
        if candidates.count == 1 { return candidates.first }
        guard !onlyIfUnique, !candidates.isEmpty else { return nil }
        // Pick the actual front window within the application family. Equal frames
        // in one process are ambiguous without a focus or main-window relationship.
        let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        let frames = candidates.compactMap { w -> (AXUIElement, pid_t, CGRect)? in
            guard let pid = processID(of: w), let frame = windowFrame(w) else { return nil }
            return (w, pid, frame)
        }
        for row in visible ?? [] {
            guard row[kCGWindowLayer as String] as? Int == 0, let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: raw) else { continue }
            let hits = frames.filter { $0.1 == pid && near($0.2, bounds) }
            if hits.count == 1 { return hits[0].0 }
            if !hits.isEmpty { break }
        }
        return preferredHelpers.count == 1 ? preferredHelpers.first : nil
    }
}
