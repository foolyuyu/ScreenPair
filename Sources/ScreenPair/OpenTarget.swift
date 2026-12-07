import AppKit

/// A known destination for a file, a link, a Dock item or a ScreenPair preview action.
struct OpenTarget {
    let bundle: String
    let document: URL?
    let existing: [AXUIElement]
    let baselineKnown: Bool

    var isWebLink: Bool { ["http", "https"].contains(document?.scheme?.lowercased() ?? "") }

    static func forURL(_ url: URL, reveal: Bool = false) -> OpenTarget? {
        if url.isFileURL, url.pathExtension.lowercased() == "app", !reveal, let bundle = Bundle(url: url)?.bundleIdentifier {
            return OpenTarget(bundle: bundle, document: nil, existing: [], baselineKnown: false)
        }
        let bundle: String
        if reveal {
            bundle = "com.apple.finder"
        } else {
            guard let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
                  let id = Bundle(url: handler)?.bundleIdentifier else { return nil }
            bundle = id
        }
        var existing: [AXUIElement] = []
        var known = true
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) {
            if let windows = attribute(applicationElement(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] {
                existing += windows
            } else { known = false }
        }
        let document = reveal ? url.deletingLastPathComponent() : url
        return OpenTarget(bundle: bundle, document: document, existing: existing, baselineKnown: known)
    }

    static func from(hit: AXUIElement, finder: Bool) -> OpenTarget? {
        var item: AXUIElement? = hit
        for _ in 0..<6 {
            guard let current = item else { break }
            let role = attribute(current, kAXRoleAttribute) as? String
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            if finder || role == NSAccessibility.Role.link.rawValue, let url = elementURL(current) {
                if finder {
                    guard url.isFileURL else { return nil }
                    let flags = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    if flags?.isDirectory == true && flags?.isPackage != true { return nil }
                }
                return forURL(url)
            }
            item = elementAttribute(current, kAXParentAttribute)
        }
        return nil
    }

    private func windowDocument(_ window: AXUIElement) -> URL? {
        guard let path = attribute(window, kAXDocumentAttribute) as? String, !path.isEmpty else { return nil }
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(string: path)
    }

    private func matches(_ url: URL, _ document: URL) -> Bool {
        document.isFileURL ? url.isFileURL && url.standardizedFileURL.path == document.standardizedFileURL.path : url == document
    }

    func matchesDocument(of window: AXUIElement) -> Bool {
        guard let document, let url = windowDocument(window) else { return false }
        return matches(url, document)
    }

    func accepts(_ window: AXUIElement) -> Bool {
        guard let document else { return true }
        if let url = windowDocument(window) { return matches(url, document) }
        return baselineKnown && !existing.contains { CFEqual($0, window) }
    }
}
