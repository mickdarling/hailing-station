#if os(macOS)
import Darwin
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
/// The stdout reader closes this gate before offering a terminal line to the dispatch queue.
final class ClipOutputReceipt: Sendable {
    private struct Envelope: Decodable {
        let type: String, phase: String?
    }

    private let terminal = Mutex(false)
    private let receipt = AsyncStream<Void>.makeStream()
    var ended: Bool { terminal.withLock { $0 } }

    func observe(_ line: Data) {
        guard !ended else { return }
        if let event = try? JSONDecoder().decode(Envelope.self, from: line),
           event.type != "session" || event.phase == "started" { return }
        end()
    }

    func end() {
        terminal.withLock {
            guard !$0 else { return }
            $0 = true
            receipt.continuation.finish()
        }
    }

    func commit(_ decision: @Sendable (OwnerClip.Failure?) -> Void) {
        terminal.withLock { decision($0 ? .streamChanged : nil) }
    }

    func waitForEnd() async { for await _ in receipt.stream {} }
}

/// The payload directory is pinned before its parent loses search permission. Creating, renaming and removing
/// payloads then use the held directory descriptor. Moving the parent cannot grant access to its children.
final class OwnerClipStageNamespace: Sendable {
    private let root: Int32
    let payloads: Int32

    init(root: Int32) throws {
        do {
            guard flock(root, LOCK_EX | LOCK_NB) == 0,
                  mkdirat(root, "payloads", 0o700) == 0 || errno == EEXIST else {
                throw OwnerClipFile.Failure.unsafeDirectory
            }
            let child = openat(root, "payloads", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw OwnerClipFile.Failure.unsafeDirectory }
            var info = stat()
            guard fstat(child, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700,
                  !CodexLauncher.hasExtendedACL(descriptor: child), fchmod(root, 0o200) == 0 else {
                close(child)
                throw OwnerClipFile.Failure.unsafeDirectory
            }
            self.root = root
            payloads = child
        } catch {
            close(root)
            throw error
        }
    }

    deinit {
        close(payloads)
        fchmod(root, 0o700)
        close(root)
    }
}

enum OwnerClipWAV {
    static func header(bytes: Int) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(36 + bytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(bytes))
        return data
    }
}
#endif
