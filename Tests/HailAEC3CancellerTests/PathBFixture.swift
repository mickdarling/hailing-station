#if os(macOS)
// swiftlint:disable file_length
import AVFAudio
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

// Keep the timing-sensitive synthetic capture fixtures serial.
@Suite(.serialized)
enum PathBTests {
    @MainActor @Suite struct AmbientWiringPathBDeadline {}
    @MainActor @Suite struct AmbientWiringPathBFraming {}
    @MainActor @Suite struct AmbientWiringPathBGuard {}
    @MainActor @Suite struct Signal {}
}

@MainActor
final class PathBFixture {
    nonisolated static let hostOrigin: UInt64 = 10_000_000_000
    let engine = AVAudioEngine()
    let player = PathBPlayer()
    let wire = PathBWire()
    let preference: MacAmbientEchoPreference
    let echoGuard: AmbientReplyEchoGuard
    private let replyClock = ReplyClock()

    var route: EchoRouteClass = .roomSpeaker
    var proof: Proof = .matching
    var setup: Setup = .install
    var observeFirstSelection = false
    var watchesForCaptureStall = true
    var preflight: Preflight = .qualified
    var mobileMode: AmbientCaptureMode?
    var voiceInstalls = 0
    var plainInstalls = 0
    var storage: AmbientEchoTapRing.Storage = .live
    var renderTap: AudioEngineOperations.Tap?
    var micTap: AudioEngineOperations.Tap?
    var onMicInstall: ((@escaping AudioEngineOperations.Tap) -> Void)?
    var routeChanged: (@Sendable () -> Void)?
    var running = false
    var bindingCurrent: Bool {
        get { timingState.bindingCurrent.load(ordering: .relaxed) }
        set { timingState.bindingCurrent.store(newValue, ordering: .relaxed) }
    }
    private let factories = FactoryCount()
    var factoryCalls: Int { factories.count.load(ordering: .relaxed) }
    var installs = 0
    var removals = 0
    var timingCalls = 0
    var qualifications = 0
    var sentMic = 0
    var rendered = 0
    private let timingState = TimingState()
    let make: @Sendable () -> (any LiveFrameEchoCanceller)?
    let baseline: Bool
    lazy var streamer = makeStreamer()

    enum Preflight: CaseIterable { case qualified, stopped, manual, foreignMixer, noBus, disconnected, invalidPCM }
    enum Setup: CaseIterable { case install, unavailable, throwsError }
    enum Proof: CaseIterable { case matching, absent, wrongEngine }

    private final class TimingState: Sendable {
        let bindingCurrent = Atomic(true)
        let proofs = Atomic(0)
    }

    private final class FactoryCount: Sendable {
        let count = Atomic(0)
    }

    private final class ReplyClock: Sendable {
        let time = Mutex(ContinuousClock.now)
    }

    init(enabled: Bool = true, baseline: Bool = false,
         make: @escaping @Sendable () -> (any LiveFrameEchoCanceller)? = { PathBProbe() }) {
        preference = MacAmbientEchoPreference(enabled: enabled)
        self.make = make
        self.baseline = baseline
        let clock = replyClock
        echoGuard = AmbientReplyEchoGuard(now: { clock.time.withLock { $0 } })
        _ = echoGuard.guarding(player)
    }

    func beginReply() { echoGuard.setReplyAudible(true) }
    func beginTail() { echoGuard.setReplyAudible(false) }
    func endTail() { replyClock.time.withLock { $0 = $0.advanced(by: AmbientReplyEchoGuard.defaultTail) } }
    func nextReply() { beginTail(); endTail(); beginReply() }

    private var capture: AudioEngineOperations {
        .init(installTap: { [unowned self] _, callback in
            micTap = callback
            onMicInstall?(callback)
        },
              removeTap: { [weak self] _ in self?.micTap = nil },
              start: { [unowned self] _ in running = true },
              stop: { [weak self] _ in self?.running = false },
              isRunning: { [unowned self] _ in running })
    }

    private func makeCapture() -> (any AudioCapturing)? {
        if let mobileMode {
            return try? echoGuard.ambientCapture(mode: mobileMode, referenceSink: nil, plainCapture: { engine in
                plainInstalls += 1
                return makeInput(engine)
            }, voiceCapture: { engine in
                voiceInstalls += 1
                return makeInput(engine)
            })
        }
        if baseline {
            return try? echoGuard.ambientCapture(mode: .plain, plainCapture: { engine in
                makeInput(engine)
            })
        }
        let timingState = timingState
        let options = AmbientLiveEchoCapture.Options(
            preference: preference, capture: capture, nativeTap: nativeTap, qualify: qualify, readTiming: readTiming,
            storage: storage, clock: .init(ticks: {
                timingState.proofs.wrappingAdd(1, ordering: .releasing)
                return Self.hostOrigin
            }, nanoseconds: { $0 }),
            makeCanceller: { [factories, make] in
                factories.count.wrappingAdd(1, ordering: .relaxed)
                return make()
            }
        )
        return echoGuard.macAmbientCapture(engine: engine, options: options)
    }

    private func makeInput(_ engine: AVAudioEngine) -> AVAudioEngineCapture {
        AVAudioEngineCapture(engine: engine, notificationCenter: .default, operations: capture)
    }

    private func makeStreamer() -> AmbientAudioStreamer? {
        makeCapture().map { capture in
            if !watchesForCaptureStall {
                // Keep the production capture and its AEC wiring. The signal fixture paces
                // its synthetic tap with the encoder and exercises no real engine watchdog.
                let input = Mirror(reflecting: capture).descendant("capture") as? AVAudioEngineCapture
                #expect(input != nil)
                input?.stallPolicy = nil
            }
            let source: any AudioCapturing =
                observeFirstSelection ? PathBObservedCapture(source: capture, wire: wire) : capture
            return AmbientAudioStreamer(capture: source, maxBacklogChunks: 20, makeStreamID: { UUID() },
                                 beforeEncode: { [wire] in await wire.enter() },
                                 afterEncode: { [wire] in await wire.encoded() },
                                 send: { [wire] in try await wire.send($0) })
        }
    }
}

extension PathBFixture {
    var nativeTap: AmbientEchoReferenceCapture.LiveRender.NativeTap {
        .init(inspect: { [unowned self] engine in
            if running { #expect(player.engine === engine) }
            let format = AVAudioFormat(standardFormatWithSampleRate: preflight == .invalidPCM ? 192_000 : 48_000,
                                       channels: 1)
            return .init(running: preflight != .stopped && setup != .unavailable, manual: preflight == .manual,
                         ownsMixer: preflight != .foreignMixer, outputBuses: preflight == .noBus ? 0 : 1,
                         directOutput: preflight != .disconnected, format: format)
        }, attach: { [unowned self] _, frames, format, tap in
            installs += 1
            if setup == .throwsError { throw EchoCancellerError.graphUnavailable }
            #expect(frames == 4_800 && format == nil)
            renderTap = tap
            return { [weak self] in
                self?.renderTap = nil
                self?.removals += 1
            }
        })
    }

    private func qualify(_ engine: AVAudioEngine) -> MacAmbientEchoRoute {
        #expect(running && player.engine === engine)
        qualifications += 1
        return MacAmbientEchoRoute(observers: [{ [weak self] callback in
            self?.routeChanged = callback
            return {}
        }], qualify: { route })
    }

    private func readTiming(_ engine: AVAudioEngine) -> MacAmbientEchoOutputUnit.TimingSource? {
        #expect(running && player.engine === engine)
        timingCalls += 1
        let proofEngine = proof == .wrongEngine ? player.otherEngine : engine
        let timingState = timingState
        let missing = proof == .absent
        let mixer = Self.stamp(rendered)
        return .init(engine: ObjectIdentifier(proofEngine), device: {
            timingState.bindingCurrent.load(ordering: .relaxed) ? 1 : 2
        }, latency: { 0.001 }, outputTime: {
            guard !missing else { return nil }
            return AVAudioTime(hostTime: mixer.hostTime - 1_000_000, sampleTime: mixer.sampleTime,
                               atRate: mixer.sampleRate)
        }, mixerTime: { mixer },
                     clock: .init(ticks: { Self.hostOrigin }, nanoseconds: { $0 }))
    }
}

extension PathBFixture {
    func warmUpReply(encoding turn: Int, sample: (Int) -> Int16 = { _ in 2_000 }) async throws {
        let proofs = timingState.proofs.load(ordering: .acquiring)
        await wire.pauseNext()
        try mic(beforeProof: true, sample: sample)
        try await encodeAfterReady(turn) { self.timingState.proofs.load(ordering: .acquiring) > proofs }
    }

    func mic(_ frames: Int = 4_800, beforeProof: Bool = false, sample: (Int) -> Int16 = { _ in 2_000 }) throws {
        let tap = try #require(micTap)
        let position = sentMic
        let buffer = try Self.buffer(frames, sample: { sample((position + $0) / 3) })
        // The warm-up callback is outside the render proof even if the producer
        // resumes draining it after the fixture has begun supplying reference.
        let time = beforeProof
            ? AVAudioTime(hostTime: Self.hostOrigin - 1, sampleTime: Int64(position), atRate: 48_000)
            : Self.stamp(position)
        tap(buffer, time)
        sentMic += frames
    }

    func render(through end: Int, sample: (Int) -> Int16 = { _ in 2_000 }) throws {
        guard let tap = renderTap else { return }
        while rendered < end {
            let position = rendered
            let count = min(4_800, end - position)
            let buffer = try Self.buffer(count, sample: { sample((position + $0) / 3) })
            tap(buffer, Self.stamp(position))
            rendered += count
        }
    }

    func waitForEncode(_ count: Int) async throws {
        try await Self.wait { [wire] in await wire.encodeCount >= count }
    }

    func feedAfterReady(_ turn: Int, probe: PathBProbe) async throws {
        let prepared = probe.preparations
        await wire.pauseNext()
        try render(through: sentMic + 5_760)
        try mic()
        try await encodeAfterReady(turn) { probe.preparations > prepared }
    }

    func encodeAfterReady(
        _ turn: Int, sourceLocation: SourceLocation = #_sourceLocation,
        ready: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        do {
            try await Self.wait(sourceLocation: sourceLocation) { await ready() }
        } catch {
            await wire.release()
            throw error
        }
        await wire.release()
        try await waitForEncode(turn)
    }

    nonisolated static func wait(
        until end: ContinuousClock.Instant? = nil,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ predicate: @escaping @Sendable () async -> Bool
    ) async throws {
        // Spend the fixture watchdog only on completed observations. Scheduler delay
        // matters only to callers that supply a production deadline.
        for _ in 0..<5_000 {
            if await predicate() { return }
            if let end { try #require(ContinuousClock.now < end, sourceLocation: sourceLocation) }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await predicate(), "Path B fixture made no progress", sourceLocation: sourceLocation)
    }

    nonisolated static func stamp(_ native: Int, rate: Int = 48_000) -> AVAudioTime {
        AVAudioTime(hostTime: hostOrigin + UInt64(native) * 1_000_000_000 / UInt64(rate),
                    sampleTime: Int64(native), atRate: Double(rate))
    }

    nonisolated static func buffer(_ frames: Int, rate: Int = 48_000, sample: (Int) -> Int16) throws
        -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)))
        buffer.frameLength = UInt32(frames)
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<frames { samples[index] = Float(sample(index)) / 32_768 }
        return buffer
    }
}

@MainActor
final class PathBPlayer: ReplyAudioPlaying, CaptureRoutedReplies {
    var engine: AVAudioEngine?
    let otherEngine = AVAudioEngine()
    var attaches = true
    var wrongEngine = false
    private(set) var restarts = 0
    var isRoutedThroughCapture: Bool { engine != nil }

    func route(through capture: AVAudioEngine?) {
        engine = attaches ? (wrongEngine && capture != nil ? otherEngine : capture) : nil
    }

    func isOnAnotherCapture(than capture: AVAudioEngine) -> Bool { engine !== capture }
    func captureEngineRestarted(_ capture: AVAudioEngine) {
        #expect(engine === capture)
        restarts += 1
    }
    func schedule(_ payload: AudioPayload, onPlayed: (@MainActor @Sendable () -> Void)?) throws {}
    func replaceQueue(with payloads: [AudioPayload], onPlayed: (@MainActor @Sendable () -> Void)?) throws {}
    func setMuted(_ muted: Bool) {}
    func cancel() {}
    func pause() {}
    func resume() throws {}
}

private struct PathBObservedCapture: AudioCapturing {
    let source: any AudioCapturing
    let wire: PathBWire

    @MainActor func start() throws -> AsyncStream<AudioCaptureBuffer> {
        let source = try source.start()
        let (stream, continuation) = AsyncStream<AudioCaptureBuffer>.makeStream()
        let forward = Task.detached {
            for await buffer in source {
                await wire.observeFirstSelection(buffer.echoSelection)
                continuation.yield(buffer)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in forward.cancel() }
        return stream
    }

    @MainActor func stop() { source.stop() }
}

actor PathBWire {
    private(set) var firstSelection: AmbientLiveEchoCapture.Selection?
    private(set) var payloads: [AudioPayload] = []
    private(set) var sendTimes: [ContinuousClock.Instant] = []
    private(set) var entered = 0
    private(set) var encodeTimes: [ContinuousClock.Instant] = []
    var encodeCount: Int { encodeTimes.count }
    private var pauseAt: Int?
    private var failSequence: Int?
    private(set) var failed = false
    private var paused: CheckedContinuation<Void, Never>?

    func observeFirstSelection(_ selection: AmbientLiveEchoCapture.Selection?) {
        if firstSelection == nil { firstSelection = selection }
    }

    func pause(on turn: Int) { pauseAt = turn }
    // A discarded capture turn can enter the encoder without incrementing encodeCount.
    func pauseNext() { pauseAt = entered + 1 }
    func enter() async {
        entered += 1
        if entered == pauseAt { await withCheckedContinuation { paused = $0 } }
    }

    func release() {
        pauseAt = nil
        paused?.resume()
        paused = nil
    }

    func encoded() { encodeTimes.append(.now) }
    func fail(on sequence: Int) { failSequence = sequence }
    func send(_ payload: AudioPayload) throws {
        if payload.sequence == failSequence {
            failed = true
            failSequence = nil
            throw EchoCancellerError.processingFailed
        }
        payloads.append(payload)
        sendTimes.append(.now)
    }
}

final class PathBProbe: LiveFrameEchoCanceller, Sendable {
    var outputLatencySamples: Int64 { 0 }
    var diagnostics: EchoDiagnostics {
        state.withLock {
            $0.preparedThrough = $0.submittedForPublication
            $0.preparations = $0.requestedPublications
        }
        return .init(state: .ready)
    }
    private let output = Output()
    private let state = Mutex(State())
    private struct State {
        var fail = false
        var submissions = 0
        var submittedThrough: Int64 = 0
        var submittedForPublication: Int64 = 0
        var requestedPublications = 0
        var preparedThrough: Int64 = 0
        var preparations = 0
        var resets = 0
        var value: @Sendable (Int64) -> Int16 = { _ in 9_000 }
    }

    var fail: Bool {
        get { state.withLock { $0.fail } }
        set { state.withLock { $0.fail = newValue } }
    }
    var stalled: Bool {
        get { output.stalled.load(ordering: .relaxed) }
        set { output.stalled.store(newValue, ordering: .relaxed) }
    }
    var submissions: Int { state.withLock { $0.submissions } }
    var submittedThrough: Int64 { state.withLock { $0.submittedThrough } }
    var preparedThrough: Int64 { state.withLock { $0.preparedThrough } }
    var preparations: Int { state.withLock { $0.preparations } }
    var resets: Int { state.withLock { $0.resets } }
    var value: @Sendable (Int64) -> Int16 {
        get { state.withLock { $0.value } }
        set { state.withLock { $0.value = newValue } }
    }

    func configure(format: EchoPCMFormat) throws(EchoCancellerError) {}
    func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError) {}
    func render(reference: EchoPCMFrame) throws(EchoCancellerError) {}
    func submit(capture: EchoPCMFrame) throws(EchoCancellerError) {
        guard !fail else { throw .processingFailed }
        let end = capture.endSample ?? capture.startSample
        let frame = EchoPCMFrame(format: capture.format, startSample: capture.startSample,
                                 samples: (capture.startSample..<end).map(value))
        output.state.withLock { $0.frames.append(frame) }
        state.withLock {
            $0.submissions += 1
            $0.submittedThrough = end
        }
    }

    func process(capture: EchoPCMFrame) throws(EchoCancellerError)
        -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) {
        throw .processingFailed
    }

    func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame] {
        state.withLock {
            // The producer installs the reader after this call returns. Its next diagnostics read
            // is on the same serial executor and confirms that publication has completed.
            $0.submittedForPublication = $0.submittedThrough
            $0.requestedPublications += 1
        }
        return output.read
    }

    func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
        output.state.withLock { state in
            let current = output.stalled.load(ordering: .relaxed) ? [] : Output.frames(in: interval, state: state)
            state.retiredThrough = max(state.retiredThrough, interval.upperBound)
            state.frames.removeAll { ($0.endSample ?? $0.startSample) <= state.retiredThrough }
            return current
        }
    }

    func reset() {
        state.withLock { $0.resets += 1 }
        output.state.withLock {
            $0.frames.removeAll()
            $0.retiredThrough = .min
        }
    }

    private final class Output: Sendable {
        struct State {
            var frames: [EchoPCMFrame] = []
            var retiredThrough: Int64 = .min
        }
        let state = Mutex(State())
        let stalled = Atomic(false)

        func read(_ interval: Range<Int64>) -> [EchoPCMFrame] {
            guard !stalled.load(ordering: .relaxed) else { return [] }
            let snapshot = state.withLock { $0 }
            return Self.frames(in: interval, state: snapshot)
        }

        static func frames(in interval: Range<Int64>, state: State) -> [EchoPCMFrame] {
            state.frames.compactMap { frame in
                let lower = max(interval.lowerBound, state.retiredThrough, frame.startSample)
                let upper = min(interval.upperBound, frame.endSample ?? frame.startSample)
                guard lower < upper else { return nil }
                let start = Int(lower - frame.startSample)
                return EchoPCMFrame(format: frame.format, startSample: lower,
                                    samples: Array(frame.samples[start..<(start + Int(upper - lower))]))
            }
        }
    }
}
#endif

#if os(macOS)
extension AudioPayload {
    var pathBSamples: [Int16] {
        bytes.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 2).map {
                Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))
            }
        }
    }
}
#endif
