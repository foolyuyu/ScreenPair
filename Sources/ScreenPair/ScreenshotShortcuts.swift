import AppKit
import Carbon

enum ShortcutMode: String, CaseIterable {
    case off, alternate, standard
    var title: String {
        switch self {
        case .off: return "只使用菜单"
        case .alternate: return "⌃⌥3 和 ⌃⌥4"
        case .standard: return "⌘⇧3 和 ⌘⇧4"
        }
    }
    var modifiers: UInt32 { self == .standard ? UInt32(cmdKey | shiftKey) : UInt32(controlKey | optionKey) }
}

enum ScreenshotCommand: UInt32 {
    case full = 3, area = 4
}

enum ShortcutError: LocalizedError {
    case unavailable, conflict, accessibility
    var errorDescription: String? {
        switch self {
        case .unavailable: return "系统未能安装快捷键监听。"
        case .conflict: return "备用截图快捷键已被占用。占用解除后 ScreenPair 会自动重试。"
        case .accessibility: return "双屏时接管 ⌘⇧3 / ⌘⇧4 需要辅助功能权限。可在系统设置中允许 ScreenPair，或选择备用组合。"
        }
    }
}

/// Only a handled key-down owns its repeats and release. Ordinary typing,
/// clipboard shortcuts and a key already held when the tap starts pass through.
struct StandardScreenshotKeys {
    private var pressed = Set<Int>()

    mutating func consume(_ type: CGEventType, _ event: CGEvent,
                          begin: (ScreenshotCommand, TimeInterval) -> Bool) -> Bool {
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let command: ScreenshotCommand
        switch key {
        case kVK_ANSI_3: command = .full
        case kVK_ANSI_4: command = .area
        default: return false
        }
        if type == .keyUp { return pressed.remove(key) != nil }
        guard type == .keyDown else { return false }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return pressed.contains(key) }
        pressed.remove(key)
        let modifiers: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        guard event.flags.intersection(modifiers) == [.maskCommand, .maskShift],
              begin(command, TimeInterval(event.timestamp) / 1e9) else { return false }
        pressed.insert(key)
        return true
    }
}

final class ScreenshotShortcuts {
    private let signature: OSType = 0x53505231
    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private var standardTap: CFMachPort?
    private var standardKeys = StandardScreenshotKeys()
    private(set) var mode: ShortcutMode = .off
    private var prepare: (ScreenshotCommand, TimeInterval, CGPoint?) -> (() -> Void)? = { _, _, _ in nil }

    func bind(to interaction: InteractionDisplay, available: @escaping () -> Bool = { true },
              perform: @escaping (ScreenshotCommand, CGDirectDisplayID, TimeInterval) -> Void) {
        prepare = { [weak interaction] command, time, point in
            guard available(), let screen = interaction?.screen(at: time, eventPoint: point) else { return nil }
            let id = displayID(screen)
            return { perform(command, id, time) }
        }
    }

    func select(_ newMode: ShortcutMode) throws {
        if newMode == .standard && !AXIsProcessTrusted() {
            releaseBindings()
            throw ShortcutError.accessibility
        }
        if newMode == mode {
            if let standardTap, !CGEvent.tapIsEnabled(tap: standardTap) {
                standardKeys = StandardScreenshotKeys()
                CGEvent.tapEnable(tap: standardTap, enable: true)
                if !CGEvent.tapIsEnabled(tap: standardTap) {
                    releaseBindings()
                    throw ShortcutError.unavailable
                }
            }
            return
        }
        if newMode == .standard {
            try installStandardTap()
            return
        }
        var next: [EventHotKeyRef] = []
        if newMode == .alternate {
            if handler == nil { try installHandler() }
            for (key, id): (Int, UInt32) in [(kVK_ANSI_3, 3), (kVK_ANSI_4, 4)] {
                var ref: EventHotKeyRef?
                let result = RegisterEventHotKey(UInt32(key), newMode.modifiers, EventHotKeyID(signature: signature, id: id),
                                                 GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
                guard result == noErr, let ref else {
                    for claimed in next { UnregisterEventHotKey(claimed) }
                    throw ShortcutError.conflict
                }
                next.append(ref)
            }
        }
        releaseBindings()
        refs = next
        mode = newMode
    }

    private func installStandardTap() throws {
        // Carbon's exclusive registration can still run alongside Apple's symbolic
        // screenshot hotkey. Consume the original event before either starts a capture.
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                         eventsOfInterest: mask, callback: { _, type, event, context in
            let pass = Unmanaged.passUnretained(event)
            guard let context else { return pass }
            let owner = Unmanaged<ScreenshotShortcuts>.fromOpaque(context).takeUnretainedValue()
            guard let tap = owner.standardTap else { return pass }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                owner.standardKeys = StandardScreenshotKeys()
                CGEvent.tapEnable(tap: tap, enable: true)
                return pass
            }
            let handled = owner.standardKeys.consume(type, event) { command, time in
                guard let run = owner.prepare(command, time, event.location) else { return false }
                // Freeze the key-down's pointer display before dispatching the capture.
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak owner] in
                    if owner?.standardTap === tap { run() }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
                return true
            }
            return handled ? nil : pass
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { throw ShortcutError.unavailable }
        releaseBindings()
        standardTap = tap
        mode = .standard
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func releaseBindings() {
        if let standardTap { CFMachPortInvalidate(standardTap) }
        standardTap = nil
        standardKeys = StandardScreenshotKeys()
        for ref in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
        mode = .off
    }

    private func installHandler() throws {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, opaque in
            guard let event, let opaque else { return OSStatus(eventNotHandledErr) }
            let instance = Unmanaged<ScreenshotShortcuts>.fromOpaque(opaque).takeUnretainedValue()
            var key = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard result == noErr, key.signature == instance.signature, instance.mode == .alternate,
                  let command = ScreenshotCommand(rawValue: key.id) else { return OSStatus(eventNotHandledErr) }
            var point = HIPoint.zero
            let hasPoint = GetEventParameter(event, EventParamName(kEventParamMouseLocation), EventParamType(typeHIPoint),
                                             nil, MemoryLayout<HIPoint>.size, nil, &point) == noErr
            instance.prepare(command, GetEventTime(event), hasPoint ? point : nil)?()
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if result != noErr { throw ShortcutError.unavailable }
    }

    deinit {
        releaseBindings()
        if let handler { RemoveEventHandler(handler) }
    }
}
