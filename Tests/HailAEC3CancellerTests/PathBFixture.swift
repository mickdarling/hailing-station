#if os(macOS)
// swiftlint:disable file_length
import AVFAudio
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

// The deadline fixture blocks optional work on the main actor while other capture fixtures need that actor.
@Suite(.serialized)
enum PathBTests {
    @MainActor @Suite struct Deadline {}
    @MainActor @Suite struct Framing {}
    @MainActor @Suite struct Guard {}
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
    var bindingCurrent = true
    var factoryCalls = 0
    var installs = 0
    var removals = 0
    var timingCalls = 0
    var qualifications = 0
    var sentMic = 0
    var rendered = 0
    let make: @MainActor () -> (any LiveFrameEchoCanceller)?
    let baseline: Bool
    lazy var streamer = makeStreamer()

    enum Preflight: CaseIterable { case qualified, stopped, manual, foreignMixer, noBus, disconnected, invalidPCM }
    enum Setup: CaseIterable { case install, unavailable, throwsError }
    enum Proof: CaseIterable { case matching, absent, wrongEngine }

    private final class ReplyClock: Sendable {
        let time = Mutex(ContinuousClock.now)
    }

    init(enabled: Bool = true, baseline: Bool = false,
         make: @escaping @MainActor () -> (any LiveFrameEchoCanceller)? = { PathBProbe() }) {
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
        let options = AmbientLiveEchoCapture.Options(
            preference: preference, capture: capture, nativeTap: nativeTap, qualify: qualify, readTiming: readTiming,
            storage: storage, clock: .init(ticks: { Self.hostOrigin }, nanoseconds: { $0 }),
            makeCanceller: { [unowned self] in
                factoryCalls += 1
                return make()
            }
        )
        return echoGuard.macAmbientCapture(engine: engine, options: options)
    }

    private func makeInput(_ engine: AVAudioEngine) -> AVAudioEngineCapture {
        AVAudioEngineCapture(engine: engine, notificationCenter: .default, operations: capture)
    }

    private func makeStreamer() -> AmbientAudioStreamer? {
        makeCapture().map {
            AmbientAudioStreamer(capture: $0, maxBacklogChunks: 20, makeStreamID: { UUID() },
                                 beforeEncode: { [wire] in await wire.enter() },
                                 afterEncode: { [wire] in await wire.encoded() },
                                 send: { [wire] in try await wire.send($0) })
        }
    }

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
        return .init(engine: ObjectIdentifier(proofEngine), device: { [unowned self] in bindingCurrent ? 1 : 2 },
                     latency: { 0.001 }, outputTime: { [unowned self] in
            guard proof != .absent else { return nil }
            let mixer = Self.stamp(rendered)
            return AVAudioTime(hostTime: mixer.hostTime - 1_000_000, sampleTime: mixer.sampleTime,
                               atRate: mixer.sampleRate)
        }, mixerTime: { [unowned self] in Self.stamp(rendered) },
                     clock: .init(ticks: { Self.hostOrigin }, nanoseconds: { $0 }))
    }
}

extension PathBFixture {
    func mic(_ frames: Int = 4_800, sample: (Int) -> Int16 = { _ in 2_000 }) throws {
        let tap = try #require(micTap)
        let position = sentMic
        let buffer = try Self.buffer(frames, sample: { sample((position + $0) / 3) })
        tap(buffer, Self.stamp(position))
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
        let submitted = probe.submissions
        await wire.pause(on: turn)
        try render(through: sentMic + 5_760)
        try mic()
        try await encodeAfterReady(turn) { probe.submissions > submitted }
    }

    func encodeAfterReady(_ turn: Int, ready: @escaping @MainActor @Sendable () -> Bool) async throws {
        do {
            try await Self.wait { await ready() }
        } catch {
            await wire.release()
            throw error
        }
        await wire.release()
        try await waitForEncode(turn)
    }

    nonisolated static func wait(
        until end: ContinuousClock.Instant = .now.advanced(by: .seconds(6)),
        _ predicate: @escaping @Sendable () async -> Bool
    ) async throws {
        while !(await predicate()) {
            try #require(ContinuousClock.now < end)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    nonisolated static func stamp(_ native: Int) -> AVAudioTime {
        AVAudioTime(hostTime: hostOrigin + UInt64(native) * 1_000_000_000 / 48_000,
                    sampleTime: Int64(native), atRate: 48_000)
    }

    nonisolated static func buffer(_ frames: Int, sample: (Int) -> Int16) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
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
    var isRoutedThroughCapture: Bool { engine != nil }

    func route(through capture: AVAudioEngine?) {
        engine = attaches ? (wrongEngine && capture != nil ? otherEngine : capture) : nil
    }

    func isOnAnotherCapture(than capture: AVAudioEngine) -> Bool { engine !== capture }
    func captureEngineRestarted(_ capture: AVAudioEngine) {}
    func schedule(_ payload: AudioPayload, onPlayed: (@MainActor @Sendable () -> Void)?) throws {}
    func replaceQueue(with payloads: [AudioPayload], onPlayed: (@MainActor @Sendable () -> Void)?) throws {}
    func setMuted(_ muted: Bool) {}
    func cancel() {}
    func pause() {}
    func resume() throws {}
}

actor PathBWire {
    private(set) var payloads: [AudioPayload] = []
    private(set) var sendTimes: [ContinuousClock.Instant] = []
    private(set) var entered = 0
    private(set) var encodeTimes: [ContinuousClock.Instant] = []
    var encodeCount: Int { encodeTimes.count }
    private var pauseAt: Int?
    private var failSequence: Int?
    private(set) var failed = false
    private var paused: CheckedContinuation<Void, Never>?

    func pause(on turn: Int) { pauseAt = turn }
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

final class PathBProbe: LiveFrameEchoCanceller {
    var outputLatencySamples: Int64 { 0 }
    var diagnostics = EchoDiagnostics(state: .ready)
    private let output = Output()
    var fail = false
    var stalled: Bool {
        get { output.state.withLock { $0.stalled } }
        set { output.state.withLock { $0.stalled = newValue } }
    }
    var submissions = 0
    private(set) var submittedThrough: Int64 = 0
    var resets = 0
    var value: (Int64) -> Int16 = { _ in 9_000 }

    func configure(format: EchoPCMFormat) throws(EchoCancellerError) {}
    func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError) {}
    func render(reference: EchoPCMFrame) throws(EchoCancellerError) {}
    func submit(capture: EchoPCMFrame) throws(EchoCancellerError) {
        guard !fail else { throw .processingFailed }
        submissions += 1
        let end = capture.endSample ?? capture.startSample
        submittedThrough = end
        let frame = EchoPCMFrame(format: capture.format, startSample: capture.startSample,
                                 samples: (capture.startSample..<end).map(value))
        output.state.withLock { $0.frames.append(frame) }
    }

    func process(capture: EchoPCMFrame) throws(EchoCancellerError)
        -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) {
        throw .processingFailed
    }

    func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame] { output.read }

    func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
        output.state.withLock { state in
            let current = state.frames.filter { interval.overlaps($0.startSample..<($0.endSample ?? $0.startSample)) }
            state.frames.removeAll { ($0.endSample ?? $0.startSample) <= interval.upperBound }
            return state.stalled ? [] : current
        }
    }

    func reset() {
        resets += 1
        output.state.withLock { $0.frames.removeAll() }
    }

    private final class Output: Sendable {
        let state = Mutex((frames: [EchoPCMFrame](), stalled: false))

        func read(_ interval: Range<Int64>) -> [EchoPCMFrame] {
            state.withLockIfAvailable { state in
                guard !state.stalled else { return [] }
                return state.frames.filter { interval.overlaps($0.startSample..<($0.endSample ?? $0.startSample)) }
            } ?? []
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
