import Foundation

/// Main-run-loop ownership. Each window has its own debounce and the full-desktop
/// sampler cannot delay these reads. A cancelled AX read may finish but cannot publish.
final class LayoutGeometryUpdates<Key: Hashable, Value> {
    private let reader = DispatchQueue(label: "ScreenPair.window-geometry", qos: .userInitiated, attributes: .concurrent)
    private var pending: [Key: (id: UUID, work: DispatchWorkItem)] = [:]

    func receive(_ key: Key, read: @escaping () -> Value?, apply: @escaping (Value) -> Void) {
        pending[key]?.work.cancel()
        let id = UUID()
        let work = DispatchWorkItem { [weak self] in
            let value = read()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pending[key]?.id == id else { return }
                self.pending.removeValue(forKey: key)
                if let value { apply(value) }
            }
        }
        pending[key] = (id, work)
        reader.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func cancel(where matches: (Key) -> Bool = { _ in true }) {
        for key in pending.keys.filter(matches) { pending.removeValue(forKey: key)?.work.cancel() }
    }

    deinit { cancel() }
}
