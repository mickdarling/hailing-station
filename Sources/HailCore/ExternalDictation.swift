#if os(macOS)
import CoreAudio
import Foundation
public import Observation

/// The probe reports only whether a supported tool is currently using input. No audio, keys or text.
@MainActor
protocol ExternalDictationProbe: AnyObject {
    func start(_ changed: @escaping @MainActor (Bool) -> Void)
    func stop()
}

/// One per station. Only the falling edge waits, so a rapid restart never leaks a syllable between takes.
@MainActor @Observable
public final class ExternalDictationMonitor {
    public private(set) var isPaused = false
    private let probe: any ExternalDictationProbe
    private let changeMask: @MainActor (Bool) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var observation: UUID?

    init(
        probe: any ExternalDictationProbe,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        changeMask: @escaping @MainActor (Bool) -> Void
    ) {
        self.probe = probe
        self.sleep = sleep
        self.changeMask = changeMask
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != (observation != nil) else { return }
        guard enabled else {
            observation = nil
            probe.stop()
            pending?.cancel()
            pending = nil
            apply(false)
            return
        }
        let id = UUID()
        observation = id
        probe.start { [weak self] recording in
            guard let self, observation == id else { return }
            receive(recording)
        }
    }

    private func receive(_ recording: Bool) {
        if recording {
            pending?.cancel()
            pending = nil
            apply(true)
        } else if isPaused, pending == nil {
            pending = Task { [weak self, sleep] in
                try? await sleep(.milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                pending = nil
                apply(false)
            }
        }
    }

    private func apply(_ paused: Bool) {
        guard isPaused != paused else { return }
        changeMask(paused)
        isPaused = paused
    }
}

/// Observe the HAL process list for launches, exits and object replacement. Subscribe before sampling
/// each input flag so both an already-running recording and a transition during setup are covered.
@MainActor
final class MacDictationProbe: ExternalDictationProbe {
    private struct Watch {
        var input: AnyObject?
        var running: AnyObject?
    }

    private let source: any MacDictationSource
    private var changed: (@MainActor (Bool) -> Void)?
    private var cancelPoll: (@MainActor () -> Void)?
    private var ticks = 0
    private var list: AnyObject?
    private var inputs: [AudioObjectID: Watch] = [:]

    init(source: any MacDictationSource = CoreAudioDictationSource()) {
        self.source = source
    }

    func start(_ changed: @escaping @MainActor (Bool) -> Void) {
        guard cancelPoll == nil else { return }
        self.changed = changed
        cancelPoll = source.poll(every: .milliseconds(100)) { [weak self] in self?.tick() }
        refresh()
    }

    func stop() {
        changed = nil
        cancelPoll?()
        cancelPoll = nil
        ticks = 0
        list = nil
        inputs.removeAll()
    }

    isolated deinit { stop() }

    private func tick() {
        guard cancelPoll != nil else { return }
        ticks = (ticks + 1) % 5
        if ticks == 0 { refresh() } else { sample() }
    }

    private func refresh() {
        guard cancelPoll != nil else { return }
        if list == nil {
            let system = AudioObjectID(kAudioObjectSystemObject)
            list = source.observe(system, kAudioHardwarePropertyProcessObjectList) { [weak self] in
                self?.refresh()
            }
        }
        let current = Set(source.processes().filter { source.matches($0) })
        inputs = inputs.filter { current.contains($0.key) }
        // isRunning can stay true while idle. Both callbacks only prompt a fresh input read.
        let sampleInput: @MainActor @Sendable () -> Void = { [weak self] in self?.sample() }
        for object in current {
            var watch = inputs[object] ?? Watch()
            watch.input = watch.input ?? source.observe(object, kAudioProcessPropertyIsRunningInput, sampleInput)
            watch.running = watch.running ?? source.observe(object, kAudioProcessPropertyIsRunning, sampleInput)
            inputs[object] = watch
        }
        sample()
    }

    private func sample() {
        changed?(inputs.keys.contains { source.runningInput($0) })
    }
}
#endif
