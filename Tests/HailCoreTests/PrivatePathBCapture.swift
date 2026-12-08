#if os(macOS)
import AVFAudio
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

@MainActor
final class PrivatePathBCapture {
    private nonisolated static let origin: UInt64 = 1_000_000_000
    private let taps = EchoTapFixture()
    private let player = Player()
    private var renderTap: AudioEngineOperations.Tap?
    private var position = 0
    private var originOfCapture = 0
    var storage: AmbientEchoTapRing.Storage = .live
    private var rendered = 0
    let echoGuard = AmbientReplyEchoGuard(tail: .zero)
    let preference = MacAmbientEchoPreference(enabled: true)
    nonisolated let encodes = Atomic(0)
    nonisolated private let readiness = Readiness()
    nonisolated private let encoderGate = SleepGate()
    nonisolated private let parkNext = Atomic(false)
    var preparedThrough: Int64 { readiness.preparedThrough.load(ordering: .acquiring) }
    weak var streamer: AmbientAudioStreamer?
    lazy var capture = makeCapture()

    private func makeCapture() -> any AudioCapturing {
        _ = echoGuard.guarding(player)
        let readiness = readiness
        let options = AmbientLiveEchoCapture.Options(
            preference: preference, capture: taps.referenceOperations.capture,
            nativeTap: .init(inspect: { _ in
                .init(running: true, manual: false, ownsMixer: true, outputBuses: 1, directOutput: true,
                      format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            }, attach: { [weak self] _, _, _, tap in
                self?.renderTap = tap
                return { [weak self] in self?.renderTap = nil }
            }), qualify: { _ in MacAmbientEchoRoute(observers: [], qualify: { .roomSpeaker }) },
            readTiming: { engine in
                let mixer = AVAudioTime(hostTime: Self.origin, sampleTime: 0, atRate: 48_000)
                let output = AVAudioTime(hostTime: Self.origin - 1_000_000, sampleTime: 0, atRate: 48_000)
                return .init(engine: ObjectIdentifier(engine), device: { 1 }, latency: { 0.001 },
                             outputTime: { output }, mixerTime: { mixer },
                             clock: .init(ticks: { Self.origin }, nanoseconds: { $0 }))
            }, storage: storage, clock: .init(ticks: {
                readiness.proofs.wrappingAdd(1, ordering: .releasing)
                return Self.origin
            }, nanoseconds: { $0 }),
            makeCanceller: { LivePCM(readiness: readiness) }
        )
        return echoGuard.macAmbientCapture(engine: AVAudioEngine(), options: options)
    }

    func feed(render: Bool = true, frames: Int = 4_800, beforeProof: Bool = false) throws {
        let pcm = try sineBuffer()
        if render {
            while rendered <= position + 4_800 {
                renderTap?(pcm, Self.timestamp(rendered))
                rendered += 4_800
            }
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        let time = beforeProof
            ? AVAudioTime(hostTime: Self.origin - 1, sampleTime: Int64(position), atRate: 48_000)
            : Self.timestamp(position)
        taps.legacyTap?(pcm, time)
        position += frames
    }

    func warmUpReply(frames: Int = 4_800) async throws {
        let proofs = readiness.proofs.load(ordering: .acquiring)
        try await withParkedEncoderTurn(render: false, frames: frames) {
            try await Self.waitFor { self.readiness.proofs.load(ordering: .acquiring) > proofs }
        }
    }

    func withReadyEncoderTurn(_ action: () async throws -> Void) async throws {
        let pcmMidpoint = Int64((position - originOfCapture + 2_400) / 3)
        try await withParkedEncoderTurn(render: true, frames: 4_800) {
            try await Self.waitFor { @MainActor in self.preparedThrough > pcmMidpoint }
            try await action()
        }
    }

    private func withParkedEncoderTurn(render: Bool, frames: Int, _ action: () async throws -> Void) async throws {
        if !render { originOfCapture = position + frames }
        parkNext.store(true, ordering: .releasing)
        do {
            try feed(render: render, frames: frames, beforeProof: !render)
            try await Self.waitFor { await self.encoderGate.isWaiting() }
            try await action()
        } catch {
            parkNext.store(false, ordering: .releasing)
            await encoderGate.fire()
            throw error
        }
        await encoderGate.fire()
    }

    nonisolated static func waitFor(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ ready: @escaping @Sendable () async throws -> Bool
    ) async throws {
        // Count completed observations so suspended polls cannot spend fixture readiness budget.
        for _ in 0..<5_000 {
            if try await ready() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(try await ready(), "Path B fixture made no progress", sourceLocation: sourceLocation)
    }

    nonisolated func releaseEncoderTurn() async { await encoderGate.fire() }

    nonisolated func parkIfArmed() async {
        if parkNext.exchange(false, ordering: .acquiring) { try? await encoderGate.sleep(.zero) }
    }

    func feedRenderForStall() throws {
        let tap = try #require(renderTap)
        let pcm = try sineBuffer()
        pcm.frameLength = 480
        tap(pcm, Self.timestamp(rendered))
        rendered += 480
    }

    func stalledTaps(count: Int) throws -> @Sendable (Int) -> ContinuousClock.Instant {
        let mic = try #require(taps.legacyTap)
        let render = try #require(renderTap)
        let pcm = try #require(AudioCaptureBuffer(copying: sineBuffer()))
        let start = self.position
        let renderStart = rendered
        position += count * 4_800
        rendered += count * 4_800
        return { index in
            let time = Self.timestamp(start + index * 4_800)
            render(pcm.pcmBuffer, Self.timestamp(renderStart + index * 4_800))
            let capturedAt = ContinuousClock.now
            mic(pcm.pcmBuffer, time)
            return capturedAt
        }
    }

    private nonisolated static func timestamp(_ native: Int) -> AVAudioTime {
        AVAudioTime(hostTime: Self.origin + UInt64(native) * 1_000_000_000 / 48_000,
                    sampleTime: Int64(native), atRate: 48_000)
    }
}

extension PrivatePathBCapture {
    private final class Player: ReplyAudioPlaying, CaptureRoutedReplies {
        private weak var engine: AVAudioEngine?
        var isRoutedThroughCapture: Bool { engine != nil }
        func isOnAnotherCapture(than capture: AVAudioEngine) -> Bool { engine !== capture }
        func route(through capture: AVAudioEngine?) { engine = capture }
        func captureEngineRestarted(_ capture: AVAudioEngine) {}
        func schedule(_ payload: AudioPayload, onPlayed: (@MainActor @Sendable () -> Void)?) throws {}
        func replaceQueue(with payloads: [AudioPayload], onPlayed: (@MainActor @Sendable () -> Void)?) throws {}
        func setMuted(_ muted: Bool) {}
        func cancel() {}
        func pause() {}
        func resume() throws {}
    }
}
#endif
