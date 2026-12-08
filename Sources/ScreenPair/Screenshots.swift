import AppKit

@MainActor final class Screenshots {
    let preview = Preview()
    private(set) var picker: SelectionPanel?
    private struct Request {
        let sequence: Int
        let display: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat

        func stillMatches(_ screen: NSScreen?) -> Bool {
            screen?.frame == frame && screen?.backingScaleFactor == scale
        }
    }
    private var selection: Request?
    private var captures: [Int: Request] = [:]
    private var sequence = 0
    private let directory: URL?
    private let takeImage: @MainActor (Target) async throws -> CGImage
    var didReadDisplay: (() -> Void)?
    var errorHandler: ((Error, CGDirectDisplayID) -> Void)?

    var present: (NSPanel) -> Void = { panel in
        if panel is SelectionPanel { panel.makeKeyAndOrderFront(nil) }
        else { panel.orderFrontRegardless() }
    }

    init(directory: URL? = nil, takeImage: @escaping @MainActor (Target) async throws -> CGImage = capture) {
        self.directory = directory
        self.takeImage = takeImage
    }

    func topologyChanged() {
        if let selection, !selection.stillMatches(screenWithID(selection.display)) { dismissPicker() }
        captures = captures.filter { $0.value.stillMatches(screenWithID($0.value.display)) }
        preview.close()
    }

    func cancel() {
        dismissPicker()
        captures.removeAll()
        preview.close()
    }

    private func dismissPicker() {
        selection = nil
        picker?.onFocusLost = nil
        picker?.orderOut(nil)
        picker = nil
    }

    func begin(_ command: ScreenshotCommand, on display: CGDirectDisplayID) {
        dismissPicker()
        preview.close()
        guard let screen = screenWithID(display) else { return }
        sequence &+= 1
        let request = Request(sequence: sequence, display: display, frame: screen.frame, scale: screen.backingScaleFactor)
        if command == .full {
            perform(Target(id: display, area: nil, window: nil), request: request, clipboard: false)
        } else {
            selection = request
            picker = select(on: screen, present: present) { [weak self] target, clipboard in
                guard let self, self.selection?.sequence == request.sequence else { return }
                self.dismissPicker()
                if let target, target.id == request.display { self.perform(target, request: request, clipboard: clipboard) }
            }
        }
    }

    private func perform(_ target: Target, request: Request, clipboard: Bool) {
        captures[request.sequence] = request
        Task { @MainActor in
            defer { captures.removeValue(forKey: request.sequence) }
            do {
                let image = try await takeImage(target)
                guard captures[request.sequence] != nil, let screen = screenWithID(request.display),
                      request.stillMatches(screen) else { return }
                if sequence == request.sequence { didReadDisplay?() }
                if clipboard {
                    guard sequence == request.sequence else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([NSImage(cgImage: image, size: .zero)])
                } else {
                    let url = try save(image, to: directory)
                    if sequence == request.sequence { preview.show(image, file: url, screen: screen, present: present) }
                }
            } catch {
                if captures[request.sequence] != nil, sequence == request.sequence,
                   request.stillMatches(screenWithID(request.display)) { errorHandler?(error, request.display) }
            }
        }
    }
}
