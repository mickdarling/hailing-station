#if os(macOS)
import Foundation
import Synchronization

/// A single writer's bounded, revocable PCM buffer. The timer owns completion independently of the requester.
final class OwnerClip: Sendable {
    enum Failure: String, Error { case invalidDuration, privacy, modeChanged, streamChanged, noAudio, busy }
    struct Result: Sendable, Equatable {
        let reason: String
        let milliseconds: Int
        let bytes: Int
        var saved: Bool { reason == "saved" }
    }
    typealias CommitGate = @Sendable (@Sendable (Failure?) -> Void) -> Void

    struct Clock: Sendable {
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var waitUntil: @Sendable (ContinuousClock.Instant) async -> Void = {
            try? await Task.sleep(until: $0, clock: .continuous)
        }
    }
    private struct State {
        var started: ContinuousClock.Instant?
        var pcm = Data()
        var ended = false
    }
    private let state = Mutex(State())
    let seconds: Int
    private let clock: Clock
    private let file: OwnerClipFile
    private let completion = AsyncStream<(Result, Data)>.makeStream(bufferingPolicy: .bufferingOldest(1))

    init(seconds: Int, name: String, home: URL, clock: Clock = .init()) throws {
        guard (1...15).contains(seconds) else { throw Failure.invalidDuration }
        self.seconds = seconds
        self.clock = clock
        file = try OwnerClipFile(name: name, home: home)
    }

    /// Called once under the writer's lock. Only complete samples wholly inside the clip are retained.
    func start(ineligible: @escaping @Sendable () -> Failure? = { nil },
               commit: @escaping CommitGate = { $0(nil) }) {
        let now = clock.now()
        state.withLock { $0.started = now }
        let deadline = now + .seconds(seconds)
        Task { [weak self, clock] in
            await clock.waitUntil(deadline)
            guard let self else { return }
            commit { failure in self.finish { ineligible() ?? failure } }
        }
    }

    func append(_ chunk: Data, offset: Int, count: Int) {
        state.withLock { current in
            guard !current.ended, let start = current.started, clock.now() < start + .seconds(seconds) else { return }
            // A nonblocking pipe may split a sample across writes. Skip its high byte only at clip start.
            let skip = current.pcm.isEmpty ? offset % 2 : 0
            let length = min(count - skip, seconds * 32_000 - current.pcm.count)
            guard length > 0 else { return }
            let index = chunk.startIndex + offset + skip
            current.pcm.append(chunk[index..<index + length])
        }
    }

    func discard(_ reason: Failure) { finish { reason } }

    private func finish(discard: () -> Failure?) {
        state.withLock { current in
            guard !current.ended, let start = current.started else { return }
            let failure = discard()
            current.ended = true
            let elapsed = min(seconds * 1_000, Int((clock.now() - start) / .milliseconds(1)))
            if !current.pcm.count.isMultiple(of: 2) { current.pcm.removeLast() }
            let reason = failure?.rawValue ?? (current.pcm.isEmpty ? Failure.noAudio.rawValue : "saved")
            let result = Result(reason: reason, milliseconds: elapsed, bytes: current.pcm.count)
            completion.continuation.yield((result, result.saved ? current.pcm : Data()))
            completion.continuation.finish()
            current.pcm = Data()
        }
    }

    /// Only a completed, eligible clip reaches private staging.
    func stageResult() async -> (Result, OwnerClipFile.Staged?) {
        for await (result, pcm) in completion.stream {
            guard result.saved else { return (result, nil) }
            do {
                return (result, try file.stage(pcm))
            } catch {
                return (result.fileFailure(error), nil)
            }
        }
        return (Result(reason: Failure.streamChanged.rawValue, milliseconds: 0, bytes: 0), nil)
    }

    func result() async -> Result {
        let (result, staged) = await stageResult()
        do {
            try staged?.publish()
            return result
        } catch {
            return result.fileFailure(error)
        }
    }
}

extension OwnerClip.Result {
    func fileFailure(_ error: any Error) -> Self {
        let reason = (error as? OwnerClipFile.Failure) ?? .writeFailed
        return Self(reason: reason.rawValue, milliseconds: milliseconds, bytes: bytes)
    }
}
#endif
