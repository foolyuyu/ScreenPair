import AppKit

/// Only infer a destination for a file URL exposed by the item under the double-click.
struct FinderHandoff {
    let bundle: String
    let document: URL?
    let existing: [AXUIElement]
    let baselineKnown: Bool

    static func from(hit: AXUIElement) -> FinderHandoff? {
        var item: AXUIElement? = hit
        for _ in 0..<6 {
            guard let current = item else { break }
            if attribute(current, kAXRoleAttribute) as? String == kAXWindowRole { break }
            if let url = attribute(current, kAXURLAttribute) as? URL, url.isFileURL {
                if url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url)?.bundleIdentifier {
                    return FinderHandoff(bundle: bundle, document: nil, existing: [], baselineKnown: false)
                }
                guard let properties = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                      properties.isDirectory != true || properties.isPackage == true,
                      let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
                      let bundle = Bundle(url: handler)?.bundleIdentifier, bundle != "com.apple.finder" else { return nil }
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
                var existing: [AXUIElement] = []
                var known = true
                for app in running {
                    if let windows = attribute(applicationElement(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] {
                        existing += windows
                    } else { known = false }
                }
                return FinderHandoff(bundle: bundle, document: url.standardizedFileURL, existing: existing, baselineKnown: known)
            }
            item = elementAttribute(current, kAXParentAttribute)
        }
        return nil
    }

    func accepts(_ window: AXUIElement) -> Bool {
        guard let document else { return true }
        if let path = attribute(window, kAXDocumentAttribute) as? String, !path.isEmpty {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(string: path)
            return url?.standardizedFileURL == document
        }
        // An app without AXDocument must expose a genuinely new window before it is moved.
        return baselineKnown && !existing.contains { CFEqual($0, window) }
    }
}
