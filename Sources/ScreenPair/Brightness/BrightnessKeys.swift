import AppKit
import IOKit.hidsystem

enum BrightnessStep: Hashable {
    case up, down

    func next(from level: Int) -> Int {
        let index = Int((Double(min(100, max(0, level))) * 16 / 100).rounded())
        let next = min(16, max(0, index + (self == .up ? 1 : -1)))
        return Int((Double(next) * 100 / 16).rounded())
    }
}

struct BrightnessKeyRoute {
    // A key-up belongs to the key sequence even if the pointer has since moved.
    private var swallowed: Set<BrightnessStep> = []

    static func routes(to display: CGDirectDisplayID, builtIn: Bool, status: BrightnessStatus?, profile: URL?) -> Bool {
        guard !builtIn, let status, let config = status.calibration, let ready = status.available else { return false }
        return ready.display == display && ready.profile == profile && config.profileURL == profile
    }

    mutating func consume(subtype: Int, data: Int, adjust: (BrightnessStep) -> Bool) -> Bool {
        guard subtype == 8 else { return false }
        let direction: BrightnessStep
        switch Int32(truncatingIfNeeded: data >> 16) {
        case NX_KEYTYPE_BRIGHTNESS_UP: direction = .up
        case NX_KEYTYPE_BRIGHTNESS_DOWN: direction = .down
        default: return false
        }
        switch (data >> 8) & 0xff {
        case 0x0a:
            let handled = adjust(direction)
            // Repeats are routed at their own pointer position. If macOS saw
            // any down in this sequence, let it finish that sequence on key-up.
            if data & 1 == 0 && handled { swallowed.insert(direction) }
            if !handled { swallowed.remove(direction) }
            return handled
        case 0x0b: return swallowed.remove(direction) != nil
        default: return false
        }
    }
}

final class BrightnessKeys {
    private var tap: CFMachPort?
    private var route = BrightnessKeyRoute()
    var adjust: ((BrightnessStep) -> Bool)?

    func enable(_ enabled: Bool) {
        guard enabled else {
            if let tap { CFMachPortInvalidate(tap) }
            tap = nil
            route = BrightnessKeyRoute()
            return
        }
        guard tap == nil else { return }
        let mask = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, event, info in
            let pass = Unmanaged.passUnretained(event)
            guard let info else { return pass }
            let owner = Unmanaged<BrightnessKeys>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                owner.route = BrightnessKeyRoute()
                if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return pass
            }
            guard type.rawValue == NSEvent.EventType.systemDefined.rawValue,
                  let key = NSEvent(cgEvent: event), key.type == .systemDefined else { return pass }
            return owner.route.consume(subtype: Int(key.subtype.rawValue), data: key.data1) {
                owner.adjust?($0) == true
            } ? nil : pass
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let tap {
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }
}
