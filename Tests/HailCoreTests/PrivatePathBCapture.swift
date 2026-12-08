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
    var storage: AmbientEchoTapRing.Storage = .live
    private var rendered = 0
    let echoGuard = AmbientReplyEchoGuard(tail: .zero)
    let preference = MacAmbientEchoPreference(enabled: true)
    nonisolated let encodes = Atomic(0)
    nonisolated private let readiness = Readiness()
    private let encoderGate = SleepGate()
    nonisolated private let parkNext = Atomic(false)
    var proofs: Int { readiness.proofs.load(ordering: .acquiring) }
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

    func feed(render: Bool = true, frames: Int = 4_800) throws {
        let pcm = try sineBuffer()
        if render {
            while rendered <= position + 4_800 {
                renderTap?(pcm, Self.timestamp(rendered))
                rendered += 4_800
            }
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        taps.legacyTap?(pcm, Self.timestamp(position))
        position += frames
    }

    func withReadyEncoderTurn(_ action: () async throws -> Void) async throws {
        let prepared = readiness.publications.load(ordering: .acquiring)
        parkNext.store(true, ordering: .releasing)
        do {
            try feed()
            try await waitUntil(timeout: .seconds(6)) { await self.encoderGate.isWaiting() }
            try await waitUntil(timeout: .seconds(6)) {
                self.readiness.publications.load(ordering: .acquiring) > prepared
            }
            try await action()
        } catch {
            parkNext.store(false, ordering: .releasing)
            await encoderGate.fire()
            throw error
        }
        await encoderGate.fire()
    }

    nonisolated func parkIfArmed() async {
        if parkNext.exchange(false, ordering: .acquiring) { try? await encoderGate.sleep(.zero) }
    }

    func stalledTaps(count: Int) throws -> @Sendable (Int) throws -> Void {
        let mic = try #require(taps.legacyTap)
        let render = try #require(renderTap)
        let pcm = try #require(AudioCaptureBuffer(copying: sineBuffer()))
        let start = self.position
        let renderStart = rendered
        position += count * 4_800
        rendered += count * 4_800
        return { index in
            render(pcm.pcmBuffer, Self.timestamp(renderStart + index * 4_800))
            mic(pcm.pcmBuffer, Self.timestamp(start + index * 4_800))
        }
    }

    private nonisolated static func timestamp(_ native: Int) -> AVAudioTime {
        AVAudioTime(hostTime: Self.origin + UInt64(native) * 1_000_000_000 / 48_000,
                    sampleTime: Int64(native), atRate: 48_000)
    }

    private final class LivePCM: LiveFrameEchoCanceller {
        var diagnostics: EchoDiagnostics { .init(state: .ready) }
        var outputLatencySamples: Int64 { 0 }
        private let output = Output()
        private let readiness: Readiness

        init(readiness: Readiness) { self.readiness = readiness }

        func configure(format: EchoPCMFormat) throws(EchoCancellerError) {}
        func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError) {}
        func render(reference: EchoPCMFrame) throws(EchoCancellerError) {}
        func submit(capture: EchoPCMFrame) throws(EchoCancellerError) {
            let marker = EchoPCMFrame(format: capture.format, startSample: capture.startSample,
                                      samples: Array(repeating: 9_000, count: capture.samples.count))
            output.samples.withLock { $0.append(marker) }
        }
        func process(capture: EchoPCMFrame) throws(EchoCancellerError)
            -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) { throw .processingFailed }
        func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame] {
            readiness.publications.wrappingAdd(1, ordering: .releasing)
            return output.read
        }

        func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
            output.samples.withLock { samples in
                let ready = samples.filter { interval.contains($0.startSample) }
                samples.removeAll { $0.startSample < interval.upperBound }
                return ready
            }
        }

        func reset() { output.samples.withLock { $0.removeAll() } }
    }

    private final class Readiness: Sendable {
        let proofs = Atomic(0)
        let publications = Atomic(0)
    }

    private final class Output: Sendable {
        let samples = Mutex<[EchoPCMFrame]>([])

        func read(_ interval: Range<Int64>) -> [EchoPCMFrame] {
            samples.withLockIfAvailable { $0.filter { interval.contains($0.startSample) } } ?? []
        }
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
