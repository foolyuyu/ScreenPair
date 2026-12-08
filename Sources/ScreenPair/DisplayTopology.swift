import AppKit

/// Count independent, awake desktops rather than attached panels. A mirror and its
/// source occupy one desktop, and a closed laptop lid can leave only an external desktop.
struct DisplayTopology: Equatable {
    struct Output: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat
        let available: Bool
        let mirrorOf: CGDirectDisplayID
    }

    let displays: [Output]
    var isExtended: Bool { displays.count > 1 }

    init(_ outputs: [Output]) {
        var independent: [Output] = []
        for output in outputs where output.available && output.mirrorOf == kCGNullDirectDisplay && !output.frame.isEmpty {
            if !independent.contains(where: { $0.id == output.id || $0.frame == output.frame }) {
                independent.append(output)
            }
        }
        displays = independent.sorted { $0.id < $1.id }
    }

    static func read(_ screens: [NSScreen] = NSScreen.screens) -> DisplayTopology {
        DisplayTopology(screens.map { screen in
            let id = displayID(screen)
            return Output(id: id, frame: screen.frame, scale: screen.backingScaleFactor,
                          available: CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0,
                          mirrorOf: CGDisplayMirrorsDisplay(id))
        })
    }

    static var screens: [NSScreen] {
        let screens = NSScreen.screens
        let ids = read(screens).displays.map(\.id)
        return screens.filter { ids.contains(displayID($0)) }
    }
}
