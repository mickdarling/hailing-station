#if os(macOS)
import AVFAudio
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

@MainActor
@Suite(.serialized) struct PathBPrivacyGateTests {
    @Test func privatePathBResumeWithholdsPCMUntilDuckConfirmation() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start()
        mac.echoGuard.setReplyAudible(true)
        try mac.feed(render: false)
        try await waitUntil { mac.encodes.load(ordering: .relaxed) == 1 }
        for turn in 2...4 {
            try mac.feed()
            try await waitUntil { mac.encodes.load(ordering: .relaxed) == turn }
        }
        try await waitUntil {
            try await rig.socket.sentFrames().contains { frame in
                if case .audio(let audio) = frame.payload { return audio.bytes.contains { $0 != 0 } }
                return false
            }
        }
        try await rig.confirmInitialPrivacy()
        try await rig.drop()
        let privateHost = try await rig.privateReconnect(parked: true)
        let before = mac.encodes.load(ordering: .relaxed)
        for _ in 0..<3 { try mac.feed() }
        try await rig.expectNoRestoredPCM()
        #expect(mac.encodes.load(ordering: .relaxed) == before)
        await #expect(privateHost.audioBeforeConfirmation() == 0)

        let oldBinding = rig.controller.binding
        try await privateHost.answer()
        try await waitUntil { @MainActor in rig.controller.binding != oldBinding }
        mac.echoGuard.setReplyAudible(false)
        for _ in 0..<4 { try mac.feed() }
        try await waitUntil { try await rig.socket.sentFrames().contains { if case .audio = $0.payload {
            return true
        }; return false } }
        await #expect(privateHost.audioBeforeConfirmation() == 0)
        try await rig.socket.push(.duckMode(on: false, reason: "device"))
        try await waitUntil { @MainActor in rig.store.duckMode[rig.endpoint.id]?.on == false }
        try await expectMaskedReplyOnWire(mac, rig: rig)
        await rig.close()
    }

    func controller(for mac: PrivatePathBCapture, rig: AmbientReconnectRig) -> AmbientListeningController {
        AmbientListeningController(
            notificationCenter: rig.center, requestPermission: { true },
            makeStreamer: { send in
                AmbientAudioStreamer(capture: mac.capture, maxBacklogChunks: 10, makeStreamID: { UUID() },
                                     beforeEncode: nil, afterEncode: { mac.encodes.wrappingAdd(1, ordering: .relaxed) },
                                     send: send)
            },
            releaseSession: {}, send: { [weak rig] audio, binding in
                guard let rig else { throw HostConnectionFailure.notReady }
                try await rig.store.sendAudio(audio, to: binding)
            }
        )
    }
}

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
    lazy var capture = makeCapture()

    private func makeCapture() -> any AudioCapturing {
        _ = echoGuard.guarding(player)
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
            }, storage: storage, clock: .init(ticks: { Self.origin }, nanoseconds: { $0 }),
            makeCanceller: { LivePCM() }
        )
        return echoGuard.macAmbientCapture(engine: AVAudioEngine(), options: options)
    }

    func feed(render: Bool = true) throws {
        let pcm = try sineBuffer()
        if render {
            while rendered <= position + 4_800 {
                renderTap?(pcm, Self.timestamp(rendered))
                rendered += 4_800
            }
        }
        taps.legacyTap?(pcm, Self.timestamp(position))
        position += 4_800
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

        func configure(format: EchoPCMFormat) throws(EchoCancellerError) {}
        func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError) {}
        func render(reference: EchoPCMFrame) throws(EchoCancellerError) {}
        func submit(capture: EchoPCMFrame) throws(EchoCancellerError) { output.samples.withLock { $0.append(capture) } }
        func process(capture: EchoPCMFrame) throws(EchoCancellerError)
            -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) { throw .processingFailed }
        func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame] { output.read }

        func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
            output.samples.withLock { samples in
                let ready = samples.filter { interval.contains($0.startSample) }
                samples.removeAll { $0.startSample < interval.upperBound }
                return ready
            }
        }

        func reset() { output.samples.withLock { $0.removeAll() } }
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
