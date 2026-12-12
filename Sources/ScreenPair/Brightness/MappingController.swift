import Foundation
import OSLog

/// Timestamp input before dispatch. An auto-repeat that arrived while the last
/// step was in flight must not start a new movement after the key is released.
struct BrightnessKeyPacing {
    static let interval: TimeInterval = 0.12
    private var earliestRepeat: TimeInterval = 0

    func accepts(repeated: Bool, receivedAt time: TimeInterval) -> Bool {
        !repeated || time >= earliestRepeat
    }

    mutating func completed(startedAt start: TimeInterval, finishedAt end: TimeInterval) {
        earliestRepeat = max(start + Self.interval, end)
    }
}

/// One worker per display. During a drag the timer writes the newest endpoint
/// as soon as the previous I/O finishes.
final class MappingController {
    private let state: DisplayMapping
    private let queue: DispatchQueue
    private let timer: DispatchSourceTimer
    private let changed: (BrightnessStatus) -> Void
    private var lastStatus: BrightnessStatus?
    private var endpoint: (BrightnessCurve, Int)?
    private var previewIssue: ((String) -> Void)?
    private var failures = 0
    private var pacing = BrightnessKeyPacing()
    private let log = Logger(subsystem: "io.github.foolyuyu.ScreenPair", category: "brightness")

    init(state: DisplayMapping, uuid: UUID, changed: @escaping (BrightnessStatus) -> Void) {
        self.state = state
        self.changed = changed
        queue = DispatchQueue(label: "ScreenPair.brightness." + uuid.uuidString, qos: .userInitiated)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.poll() }
        schedule(0)
        timer.resume()
    }

    private func schedule(_ delay: TimeInterval) {
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(delay < 1 ? 5 : 150))
    }

    private func publish() {
        let status = state.status
        guard lastStatus != status else { return }
        lastStatus = status
        DispatchQueue.main.async { [changed] in changed(status) }
    }

    private func poll() {
        let start = ProcessInfo.processInfo.systemUptime
        let isKeyStep = state.hasPendingStep
        do {
            if let (curve, level) = endpoint {
                endpoint = nil
                try state.preview(curve, level: level)
            }
            schedule(try state.poll())
            failures = 0
        } catch {
            state.failedPoll()
            if let previewIssue {
                DispatchQueue.main.async { previewIssue(error.localizedDescription) }
            }
            if failures == 0 { log.error("\(error.localizedDescription, privacy: .public)") }
            failures = min(5, failures + 1)
            schedule(pow(2, Double(failures - 1)))
        }
        if isKeyStep {
            pacing.completed(startedAt: start, finishedAt: ProcessInfo.processInfo.systemUptime)
        }
        publish()
    }

    func step(_ direction: BrightnessStep, repeated: Bool) {
        let received = ProcessInfo.processInfo.systemUptime
        queue.async {
            guard self.pacing.accepts(repeated: repeated, receivedAt: received) else { return }
            if self.state.step(direction, repeated: repeated) { self.schedule(0) }
        }
    }

    func environmentChanged(paused: Bool) {
        queue.async {
            self.pacing = BrightnessKeyPacing()
            do { try self.state.finishKeyboardRun() }
            catch { self.log.error("\(error.localizedDescription, privacy: .public)") }
            self.state.paused = paused
            self.state.invalidate()
            self.schedule(0)
        }
    }

    func begin(issue: @escaping (String) -> Void, completion: @escaping (Result<BrightnessEditorValues, Error>) -> Void) {
        queue.async {
            self.endpoint = nil
            let result = Result { try self.state.begin() }
            self.previewIssue = issue
            self.publish()
            DispatchQueue.main.async { completion(result) }
        }
    }

    func preview(_ curve: BrightnessCurve, level: Int) {
        queue.async { self.endpoint = (curve, level); self.schedule(0) }
    }

    func save(_ curve: BrightnessCurve, name: String, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            self.endpoint = nil
            let result = Result { try self.state.save(curve, name: name) }
            if case .success = result { self.previewIssue = nil }
            self.publish()
            self.schedule(0)
            DispatchQueue.main.async { completion(result) }
        }
    }

    func cancel() {
        queue.async {
            self.endpoint = nil
            self.previewIssue = nil
            do { try self.state.cancel() } catch { self.log.error("\(error.localizedDescription, privacy: .public)") }
            self.publish()
            self.schedule(0)
        }
    }

    func stop() {
        queue.sync {
            timer.cancel()
            do { try state.finishKeyboardRun() }
            catch { log.error("\(error.localizedDescription, privacy: .public)") }
            do {
                try state.cancel()
                try state.restoreProfile()
            } catch { log.error("\(error.localizedDescription, privacy: .public)") }
        }
    }
}
