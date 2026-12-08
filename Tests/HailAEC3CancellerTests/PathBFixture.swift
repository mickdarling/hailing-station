#if os(macOS)
// swiftlint:disable file_length
import AVFAudio
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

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
        if baseline {
            return try? echoGuard.ambientCapture(mode: .plain, plainCapture: { engine in
                AVAudioEngineCapture(engine: engine, notificationCenter: .default, operations: capture)
            })
        }
        let options = AmbientLiveEchoCapture.Options(
            preference: preference, capture: capture, install: install, qualify: qualify, timing: timing,
            storage: storage, clock: .init(ticks: { Self.hostOrigin }, nanoseconds: { $0 }),
            makeCanceller: { [unowned self] in
                factoryCalls += 1
                return make()
            }
        )
        return echoGuard.macAmbientCapture(engine: engine, options: options)
    }

    private func makeStreamer() -> AmbientAudioStreamer? {
        makeCapture().map {
            AmbientAudioStreamer(capture: $0, maxBacklogChunks: 20, makeStreamID: { UUID() },
                                 beforeEncode: { [wire] in await wire.enter() },
                                 afterEncode: { [wire] in await wire.encoded() },
                                 send: { [wire] in await wire.send($0) })
        }
    }

    private func install(_ engine: AVAudioEngine, tap: @escaping AudioEngineOperations.Tap) throws
        -> (@MainActor () -> Void)? {
        #expect(running && player.engine === engine)
        installs += 1
        if setup == .unavailable { return nil }
        if setup == .throwsError { throw EchoCancellerError.graphUnavailable }
        renderTap = tap
        return { [weak self] in
            self?.renderTap = nil
            self?.removals += 1
        }
    }

    private func qualify(_ engine: AVAudioEngine) -> MacAmbientEchoRoute {
        #expect(running && player.engine === engine)
        qualifications += 1
        return MacAmbientEchoRoute(observers: [{ [weak self] callback in
            self?.routeChanged = callback
            return {}
        }], qualify: { route })
    }

    private func timing(_ engine: AVAudioEngine) -> AmbientLiveEchoCapture.TimingProvider? {
        #expect(running && player.engine === engine)
        timingCalls += 1
        return .init(isCurrent: { [unowned self] in bindingCurrent }, measure: { [unowned self] route in
            if proof == .absent { return nil }
            let actual = try? controlledProof()
            return actual.flatMap { measurement in
                .init(route: route, replyEngine: ObjectIdentifier(proof == .matching ? engine : player.otherEngine),
                      mixerToPlayoutNanoseconds: measurement.delay, uncertaintyNanoseconds: measurement.error)
            }
        })
    }
}

extension PathBFixture {
    // The offset is zero in this fixture because the mixer anchor is already later by the presentation latency.
    private func controlledProof() throws -> (delay: Int64, error: UInt64) {
        let mixer = Self.stamp(0)
        let output = AVAudioTime(hostTime: Self.hostOrigin - 1_000_000, sampleTime: 0, atRate: 48_000)
        return try #require(MacAmbientEchoOutputUnit.measure(
            mixer: .init(mixer), output: .init(output), confirmedOutput: .init(output), hardwareLatency: 0.001,
            clock: .init(ticks: { Self.hostOrigin }, nanoseconds: { $0 })
        ))
    }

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

    static func wait(_ predicate: @escaping @Sendable () async -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(6))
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
    private(set) var entered = 0
    private(set) var encodeCount = 0
    private var pauseAt: Int?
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

    func encoded() { encodeCount += 1 }
    func send(_ payload: AudioPayload) { payloads.append(payload) }
}

final class PathBProbe: LiveFrameEchoCanceller {
    var outputLatencySamples: Int64 { 0 }
    var diagnostics = EchoDiagnostics(state: .ready)
    var frames: [EchoPCMFrame] = []
    var fail = false
    var stalled = false
    var submissions = 0
    var resets = 0
    var value: (Int64) -> Int16 = { _ in 9_000 }

    func configure(format: EchoPCMFormat) throws(EchoCancellerError) {}
    func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError) {}
    func render(reference: EchoPCMFrame) throws(EchoCancellerError) {}
    func submit(capture: EchoPCMFrame) throws(EchoCancellerError) {
        guard !fail else { throw .processingFailed }
        submissions += 1
        let end = capture.endSample ?? capture.startSample
        frames.append(EchoPCMFrame(format: capture.format, startSample: capture.startSample,
                                   samples: (capture.startSample..<end).map(value)))
    }

    func process(capture: EchoPCMFrame) throws(EchoCancellerError)
        -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) {
        throw .processingFailed
    }

    func takeReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
        let current = frames.filter { interval.overlaps($0.startSample..<($0.endSample ?? $0.startSample)) }
        frames.removeAll { ($0.endSample ?? $0.startSample) <= interval.upperBound }
        return stalled ? [] : current
    }

    func reset() { resets += 1; frames.removeAll() }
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
