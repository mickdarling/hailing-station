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
        await rig.close()
    }

    func controller(for mac: PrivatePathBCapture, rig: AmbientReconnectRig) -> AmbientListeningController {
        AmbientListeningController(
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
    }
}
#endif
