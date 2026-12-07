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
    case unavailable, conflict
    var errorDescription: String? {
        switch self {
        case .unavailable: return "系统未能安装快捷键监听。"
        case .conflict: return "快捷键已被占用。请关闭其他截图工具的同组快捷键，或选择另一组。使用 ⌘⇧3/4 时，可在「系统设置 → 键盘 → 键盘快捷键 → 截屏」关闭对应的两个保存截图动作。"
        }
    }
}

final class ScreenshotShortcuts {
    private let signature: OSType = 0x53505231
    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private(set) var mode: ShortcutMode = .off
    private var action: ((ScreenshotCommand, TimeInterval) -> Void)?

    func bind(to interaction: InteractionDisplay, perform: @escaping (ScreenshotCommand, CGDirectDisplayID, TimeInterval) -> Void) {
        action = { [weak interaction] command, time in
            guard let screen = interaction?.screen(at: time) else { return }
            perform(command, displayID(screen), time)
        }
    }

    func select(_ newMode: ShortcutMode) throws {
        guard newMode != mode else { return }
        var next: [EventHotKeyRef] = []
        if newMode != .off {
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
        for ref in refs { UnregisterEventHotKey(ref) }
        refs = next
        mode = newMode
    }

    private func installHandler() throws {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, opaque in
            guard let event, let opaque else { return OSStatus(eventNotHandledErr) }
            let instance = Unmanaged<ScreenshotShortcuts>.fromOpaque(opaque).takeUnretainedValue()
            var key = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard result == noErr, key.signature == instance.signature, instance.mode != .off,
                  let command = ScreenshotCommand(rawValue: key.id) else { return OSStatus(eventNotHandledErr) }
            instance.action?(command, GetEventTime(event))
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if result != noErr { throw ShortcutError.unavailable }
    }

    deinit {
        for ref in refs { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}
