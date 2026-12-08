#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

extension PathBPrivacyGateTests {
    @Test func heldElsewhereKeepsUnqualifiedPathBReplyBytesZero() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start(listening: false)
        try await rig.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        try await waitUntil { @MainActor in
            rig.store.duckMode[rig.endpoint.id]?.reason == "held_elsewhere"
        }
        await rig.controller.turnOn(for: try rig.currentBinding())
        try await expectMaskedReplyOnWire(mac, rig: rig)
        await rig.close()
    }

    func expectMaskedReplyOnWire(_ mac: PrivatePathBCapture, rig: AmbientReconnectRig) async throws {
        let socket = rig.socket
        let previous = try await lastAudio(on: socket)
        let maskedSequence = (previous?.sequence ?? -1) + 5
        #expect(mac.preference.isEnabled)
        mac.echoGuard.setReplyAudible(true)
        let start = mac.encodes.load(ordering: .relaxed)
        for turn in 1...6 {
            try mac.feed(render: false)
            try await waitUntil { mac.encodes.load(ordering: .relaxed) >= start + turn }
        }
        try await waitUntil { try await self.lastAudio(on: socket).map { $0.sequence >= maskedSequence } == true }
        let masked = try #require(try await lastAudio(on: socket))
        #expect(masked.bytes == Data(count: AmbientAudioFormat.chunkBytes))
    }

    private func lastAudio(on socket: ScriptedSocket) async throws -> AudioPayload? {
        try await socket.sentFrames().reversed().compactMap { frame in
            if case .audio(let audio) = frame.payload { return audio }
            return nil
        }.first
    }
}
#endif
