#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

extension AmbientWiringPathBPrivacyGateTests {
    @Test func duckOffWithholdsReadyPathBPCMAndReportsFailedPrivacy() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        try await startWithReplacement(mac, rig: rig)
        try await rig.confirmInitialPrivacy()

        try await mac.withReadyEncoderTurn { try await dropPathBTransport(rig) }
        let host = try await rig.privateReconnect(response: .off)
        let before = mac.encodes.load(ordering: .relaxed)
        try await host.answer()
        try await PrivatePathBCapture.waitFor { @MainActor in rig.store.duckMode[rig.endpoint.id]?.on == false }
        for _ in 0..<4 { try mac.feed() }

        #expect(rig.notices.map(\.outcome) == [.failed])
        #expect(rig.notices.last?.reason == .privacy)
        try await rig.expectNoRestoredPCM()
        #expect(mac.encodes.load(ordering: .relaxed) == before)
        try await PrivatePathBCapture.waitFor { @MainActor in
            rig.controller.listeningState == .stopped(.legacy(.privacyUnconfirmed))
        }
        try await rig.expectNoRestoredPCM()
        await rig.close()
    }

    @Test func heldElsewhereWithholdsReadyPathBPCMUntilLiveDuckConfirmation() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        try await startWithReplacement(mac, rig: rig)
        try await rig.confirmInitialPrivacy()
        let original = rig.controller.binding

        try await mac.withReadyEncoderTurn { try await dropPathBTransport(rig) }
        let host = try await rig.privateReconnect()
        let before = mac.encodes.load(ordering: .relaxed)
        try await rig.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        try await PrivatePathBCapture.waitFor { @MainActor in
            rig.store.duckMode[rig.endpoint.id] == DuckModeStatus(on: true, reason: "held_elsewhere")
        }
        for _ in 0..<4 { try mac.feed() }

        #expect(rig.store.privacySwitch(rig.endpoint.id).shown == .unconfirmed)
        #expect(rig.controller.binding == original && rig.controller.reconnect.isPending)
        #expect(rig.notices.isEmpty)
        try await rig.expectNoRestoredPCM()
        #expect(mac.encodes.load(ordering: .relaxed) == before)
        try await host.answer()
        try await PrivatePathBCapture.waitFor { @MainActor in rig.controller.binding != original }
        #expect(await host.audioBeforeConfirmation() == 0)
        mac.echoGuard.setReplyAudible(false)
        let stream = try #require(mac.streamer?.streamID)
        try mac.feed(render: false)
        try await PrivatePathBCapture.waitFor { @MainActor in mac.streamer?.streamID != stream }
        for _ in 0..<4 { try mac.feed() }
        try await PrivatePathBCapture.waitFor { @MainActor in rig.notices.map(\.outcome) == [.applied] }
        #expect(rig.notices.map(\.outcome) == [.applied])
        #expect(await host.audioBeforeConfirmation() == 0)
        await rig.close()
    }

    @Test func freshPathBStreamLeavesParkedPrivacyUnconfirmedBeforeHeldElsewhere() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        rig.capabilities.append(ModeSnapshot.capability)
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start(listening: false, mode: .duckMode(on: true))
        #expect(rig.store.privacySwitch(rig.endpoint.id).shown == .confirmedPrivate)

        await rig.controller.turnOn(for: try rig.currentBinding())
        // Warm up with a partial packet so the very first full wire packet includes ready PCM.
        try await feedReply(mac, warmupFrames: 480)
        try await expectReplacement(on: rig.socket, sequence: 0)
        #expect(rig.store.privacySwitch(rig.endpoint.id).shown == .unconfirmed)

        try await rig.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        try await PrivatePathBCapture.waitFor { @MainActor in
            rig.store.duckMode[rig.endpoint.id] == DuckModeStatus(on: true, reason: "held_elsewhere")
        }
        #expect(rig.store.privacySwitch(rig.endpoint.id).shown == .unconfirmed)
        #expect(!rig.store.privacySwitch(rig.endpoint.id).isPrivate)
        await rig.close()
    }

    @Test func heldElsewhereKeepsUnqualifiedPathBReplyBytesZero() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start(listening: false)
        try await rig.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        try await PrivatePathBCapture.waitFor { @MainActor in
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
            try await PrivatePathBCapture.waitFor { mac.encodes.load(ordering: .relaxed) >= start + turn }
        }
        try await PrivatePathBCapture.waitFor {
            try await self.lastAudio(on: socket).map { $0.sequence >= maskedSequence } == true
        }
        let masked = try #require(try await lastAudio(on: socket))
        #expect(masked.bytes == Data(count: AmbientAudioFormat.chunkBytes))
    }

    private func lastAudio(on socket: ScriptedSocket) async throws -> AudioPayload? {
        try await socket.sentFrames().reversed().compactMap { frame in
            if case .audio(let audio) = frame.payload { return audio }
            return nil
        }.first
    }

    private func startWithReplacement(_ mac: PrivatePathBCapture, rig: AmbientReconnectRig) async throws {
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start()
        try await feedReply(mac, warmupFrames: 4_800)
        try await expectReplacement(on: rig.socket)
    }

    func feedReply(_ mac: PrivatePathBCapture, warmupFrames: Int) async throws {
        let first = mac.encodes.load(ordering: .relaxed) + 1
        mac.echoGuard.setReplyAudible(true)
        try await mac.warmUpReply(frames: warmupFrames)
        try await PrivatePathBCapture.waitFor { mac.encodes.load(ordering: .relaxed) >= first }
        for offset in 1...3 {
            try await mac.withReadyEncoderTurn {}
            try await PrivatePathBCapture.waitFor { mac.encodes.load(ordering: .relaxed) >= first + offset }
        }
    }

    private func expectReplacement(on socket: ScriptedSocket, sequence: Int = 1) async throws {
        try await PrivatePathBCapture.waitFor { try await self.lastAudio(on: socket).map {
            $0.sequence >= sequence
        } == true }
        let packet = try #require(try await socket.sentFrames().compactMap { frame -> AudioPayload? in
            if case .audio(let audio) = frame.payload, audio.sequence == sequence { return audio }
            return nil
        }.first)
        try #require(packet.bytes.count == AmbientAudioFormat.chunkBytes)
        let hasReplacement = packet.bytes.withUnsafeBytes {
            let bytes = $0
            return stride(from: 1_440, to: 1_760, by: 2).allSatisfy { offset in
                let sample = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                return (7_000...11_000).contains(sample)
            }
        }
        #expect(hasReplacement)
    }
}
#endif
