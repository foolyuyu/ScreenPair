import Foundation
import ScreenPairCore

/// Accessed on the main run loop, along with the accepted samples. Cancelling the
/// scheduled write on flush keeps an old sleep timer from writing a newer batch early.
final class LayoutArchiveFile {
    private(set) var archive: LayoutArchive
    private let url: URL?
    private var scheduled: DispatchWorkItem?
    private var dirty = false
    private var nextPrune: Date
    private var lastWrite: Date

    init(url: URL?, now: Date = Date()) {
        self.url = url
        lastWrite = now
        nextPrune = now
        archive = LayoutArchive(data: url.flatMap { try? Data(contentsOf: $0) })
        pruneIfDue(at: now)
    }

    func pruneIfDue(at now: Date = Date()) {
        guard now >= nextPrune else { return }
        nextPrune = now.addingTimeInterval(3600)
        if archive.prune(at: now) { changed() }
    }

    func record(_ windows: [(WindowSignature, WindowPlacement)], on displays: [Display],
                replacing previous: [WindowSignature] = [], at now: Date = Date()) {
        guard Set(displays.map(\.id)).count > 1 else { return }
        let layoutChanged = archive.record(windows, on: displays, at: now, replacing: previous)
        if !windows.isEmpty { dirty = true } // Also flush the exact last-seen dates before sleep/exit.
        if layoutChanged || (dirty && now.timeIntervalSince(lastWrite) >= 86400) { changed() }
    }

    private func changed() {
        dirty = true
        guard url != nil, scheduled == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        scheduled = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func flush() {
        scheduled?.cancel()
        scheduled = nil
        guard dirty, let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try archive.encoded().write(to: url, options: .atomic)
            lastWrite = Date()
            dirty = false
        } catch {
            NSLog("ScreenPair 布局记忆未能保存 %@", error.localizedDescription)
            changed()
        }
    }

    deinit { scheduled?.cancel() }
}
