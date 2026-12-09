#if os(macOS)
import AVFAudio
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

@MainActor
@Suite(.serialized) struct AmbientWiringPathBPrivacyGateTests {
    @Test func privatePathBResumeWithholdsPCMUntilDuckConfirmation() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start()
        try await feedReply(mac, warmupFrames: 4_800)
        try await PrivatePathBCapture.waitFor {
            try await rig.socket.sentFrames().contains { frame in
                if case .audio(let audio) = frame.payload { return audio.bytes.contains { $0 != 0 } }
                return false
            }
        }
        try await rig.confirmInitialPrivacy()
        try await dropPathBTransport(rig)
        let privateHost = try await rig.privateReconnect(parked: true)
        let before = mac.encodes.load(ordering: .relaxed)
        for _ in 0..<3 { try mac.feed() }
        try await rig.expectNoRestoredPCM()
        #expect(mac.encodes.load(ordering: .relaxed) == before)
        await #expect(privateHost.audioBeforeConfirmation() == 0)

        let oldBinding = rig.controller.binding
        try await privateHost.answer()
        try await PrivatePathBCapture.waitFor { @MainActor in rig.controller.binding != oldBinding }
        mac.echoGuard.setReplyAudible(false)
        for _ in 0..<4 { try mac.feed() }
        try await PrivatePathBCapture.waitFor {
            try await rig.socket.sentFrames().contains { frame in
                if case .audio(let audio) = frame.payload { return audio.isResume }
                return false
            }
        }
        await #expect(privateHost.audioBeforeConfirmation() == 0)
        let resumed = try #require(mac.streamer?.streamID)
        try await rig.socket.push(.duckMode(on: false, reason: "device"))
        try await PrivatePathBCapture.waitFor { @MainActor in rig.store.duckMode[rig.endpoint.id]?.on == false }
        try await expectMaskedReplyOnWire(mac, rig: rig)
        #expect(mac.streamer?.streamID == resumed)
        await rig.close()
    }

    func dropPathBTransport(_ rig: AmbientReconnectRig) async throws {
        try await rig.drop()
        try await PrivatePathBCapture.waitFor { @MainActor in rig.controller.reconnect.isPending }
    }

    func controller(for mac: PrivatePathBCapture, rig: AmbientReconnectRig) -> AmbientListeningController {
        let controller = AmbientListeningController(
            notificationCenter: rig.center, requestPermission: { true },
            makeStreamer: { send in
                let streamer = AmbientAudioStreamer(
                    capture: mac.capture, maxBacklogChunks: 10, makeStreamID: { UUID() },
                    beforeEncode: { await mac.parkIfArmed() },
                    afterEncode: { mac.encodes.wrappingAdd(1, ordering: .relaxed) }, send: send
                )
                mac.streamer = streamer
                return streamer
            },
            releaseSession: {}, send: { [weak rig] audio, binding in
                guard let rig else { throw HostConnectionFailure.notReady }
                try await rig.store.sendAudio(audio, to: binding)
            }
        )
        let testInstant = ContinuousClock.now
        controller.reconnect.now = { testInstant }
        controller.reconnect.sleep = { _ in throw CancellationError() }
        return controller
    }
}
extension PrivatePathBCapture {
    final class LivePCM: LiveFrameEchoCanceller {
        var diagnostics: EchoDiagnostics {
            // The preceding producer turn has now installed the reader on the selection.
            readiness.preparedThrough.store(requestedThrough, ordering: .releasing)
            return .init(state: .ready)
        }
        private var submittedThrough: Int64 = 0
        private var requestedThrough: Int64 = 0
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
            submittedThrough = capture.endSample ?? capture.startSample
        }
        func process(capture: EchoPCMFrame) throws(EchoCancellerError)
            -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) { throw .processingFailed }
        func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame] {
            requestedThrough = submittedThrough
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

    final class Readiness: Sendable {
        let proofs = Atomic(0)
        let preparedThrough = Atomic<Int64>(0)
    }

    private final class Output: Sendable {
        let samples = Mutex<[EchoPCMFrame]>([])

        func read(_ interval: Range<Int64>) -> [EchoPCMFrame] {
            samples.withLockIfAvailable { $0.filter { interval.contains($0.startSample) } } ?? []
        }
    }
}
#endif
