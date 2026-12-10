import AppKit

/// Keep restore notifications subscribed before the Dock handles a click. A minimized Dock
/// tile belongs to the Dock, while the exact restored AX window belongs to another process.
final class WindowEvents {
    private var observers: [pid_t: AXObserver] = [:]
    private(set) var minimized = Set<AXUIElement>()
    var received: ((pid_t, AXUIElement, String) -> Void)?

    private let geometryNames = [kAXMovedNotification, kAXResizedNotification]
    var geometryChanged: ((pid_t, AXUIElement) -> Void)? {
        didSet {
            guard (oldValue == nil) != (geometryChanged == nil) else { return }
            for (pid, observer) in observers { configureGeometry(observer, app: applicationElement(pid)) }
        }
    }

    @discardableResult private func configureGeometry(_ observer: AXObserver, app: AXUIElement) -> Bool {
        var subscribed = false
        for name in geometryNames {
            if geometryChanged != nil {
                if AXObserverAddNotification(observer, app, name as CFString, Unmanaged.passUnretained(self).toOpaque()) == .success {
                    subscribed = true
                }
            } else { AXObserverRemoveNotification(observer, app, name as CFString) }
        }
        return subscribed
    }

    func watches(_ pid: pid_t) -> Bool { observers[pid] != nil }

    func watch(_ pid: pid_t) {
        guard pid != getpid(), observers[pid] == nil else { return }
        var observer: AXObserver?
        let callback: AXObserverCallback = { observer, element, notification, context in
            guard let context else { return }
            let owner = Unmanaged<WindowEvents>.fromOpaque(context).takeUnretainedValue()
            // A destroyed element may no longer answer AXUIElementGetPid.
            guard let pid = processID(of: element) ?? owner.observers.first(where: { $0.value === observer })?.key else { return }
            if owner.geometryNames.contains(notification as String) {
                owner.geometryChanged?(pid, element)
                return
            }
            switch notification as String {
            case kAXWindowMiniaturizedNotification: owner.minimized.insert(element)
            case kAXWindowDeminiaturizedNotification, kAXUIElementDestroyedNotification: owner.minimized.remove(element)
            default: break
            }
            owner.received?(pid, element, notification as String)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let app = applicationElement(pid)
        let context = Unmanaged.passUnretained(self).toOpaque()
        var subscribed = false
        for name in [kAXWindowCreatedNotification, kAXCreatedNotification, kAXSheetCreatedNotification, kAXWindowDeminiaturizedNotification,
                     kAXWindowMiniaturizedNotification, kAXUIElementDestroyedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
                     kAXMenuOpenedNotification, kAXMenuClosedNotification, kAXMenuItemSelectedNotification] {
            if AXObserverAddNotification(observer, app, name as CFString, context) == .success { subscribed = true }
        }
        if geometryChanged != nil, configureGeometry(observer, app: app) { subscribed = true }
        guard subscribed else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
        // A window may already be minimized when ScreenPair starts. Seed once, off the input path.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            let initial = windows.filter { attribute($0, kAXMinimizedAttribute) as? Bool == true }
            DispatchQueue.main.async {
                guard let self, self.observers[pid] === observer else { return }
                for w in initial where attribute(w, kAXMinimizedAttribute) as? Bool == true { self.minimized.insert(w) }
            }
        }
    }

    func remove(_ pid: pid_t) {
        minimized = minimized.filter { window in processID(of: window).map { $0 != pid } ?? false }
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    deinit { stop() }

    func stop() {
        minimized.removeAll()
        for pid in Array(observers.keys) { remove(pid) }
    }
}
