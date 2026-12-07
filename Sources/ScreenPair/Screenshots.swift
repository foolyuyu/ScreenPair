import AppKit

@MainActor final class Screenshots {
    let preview = Preview()
    private var picker: SelectionPanel?
    private var selectingDisplay: CGDirectDisplayID?
    private var request = 0
    var errorHandler: ((Error) -> Void)?

    func topologyChanged() {
        if let id = selectingDisplay, !NSScreen.screens.contains(where: { displayID($0) == id }) { cancel() }
        // A screen can be rearranged or resized even when its identifier is unchanged.
        if let picker, let id = selectingDisplay, let screen = NSScreen.screens.first(where: { displayID($0) == id }),
           picker.frame != screen.frame { cancel() }
        preview.close()
    }

    func cancel() {
        picker?.onFocusLost = nil
        picker?.orderOut(nil)
        picker = nil
        selectingDisplay = nil
    }

    func begin(area: Bool) {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) else { return }
        request &+= 1
        cancel()
        preview.close()
        if area {
            selectingDisplay = displayID(screen)
            picker = select(on: screen) { [weak self] target, clipboard in
                self?.cancel()
                if let target { self?.perform(target, clipboard: clipboard) }
            }
        } else {
            perform(Target(id: displayID(screen), area: nil, window: nil), clipboard: false)
        }
    }

    private func perform(_ target: Target, clipboard: Bool) {
        let sequence = request
        Task { @MainActor in
            do {
                let image = try await capture(target)
                if clipboard {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([NSImage(cgImage: image, size: .zero)])
                } else {
                    let url = try save(image)
                    if sequence == request, let screen = NSScreen.screens.first(where: { displayID($0) == target.id }) {
                        preview.show(image, file: url, screen: screen)
                    }
                }
            } catch {
                errorHandler?(error)
            }
        }
    }
}
