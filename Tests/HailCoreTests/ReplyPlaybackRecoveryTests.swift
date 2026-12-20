import Foundation
@testable import HailCore
import HailProtocol
import Testing

@MainActor
extension ReplyPlaybackRecoveryTests {
    @Test func fragmentationIsBoundedAcrossCompletedReplies() {
        let event = idleAudio(idleReply(), sequence: 0, final: true, byte: 1)
        guard case .audio(var tiny) = event.frame.payload else {
            Issue.record("Missing PCM")
            return
        }
        tiny.bytes = Data([1, 0])
        var archive = ReplyReplayArchive()
        let first = ReplyStreamKey(endpointID: "main", replyID: UUID())
        let second = ReplyStreamKey(endpointID: "main", replyID: UUID())
        archive.retain(Array(repeating: tiny, count: 8_192), for: first, protecting: nil)
        #expect(archive.keys == [first])
        archive.retain([tiny], for: second, protecting: nil)
        #expect(archive.keys == [second] && archive.bytes == 2)
    }

    @Test func retiredAudioRefreshesEndpointSilenceWithoutEnteringHistory() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(capabilities: ["receive_replies"])
        let rig = IdleRig(), host = ready.endpoint.id, first = idleReply(), waiting = idleReply()
        ready.store.wireReplyPlayback(rig.controller)
        rig.controller.ingest(idleAudio(first, sequence: 0, final: true, byte: 1, endpoint: host))
        rig.player.completeReply()
        rig.controller.ingest(firstAudioText(waiting, endpoint: host))
        rig.advance(by: .seconds(15))
        try await ready.socket.push(FrameCoding.encode(idleAudio(first, sequence: 0, final: true, byte: 2).frame))
        try await ready.socket.push(.mediaMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in ready.store.mediaMode[host]?.reason == "voice" }
        rig.advance(by: .seconds(6))
        #expect(rig.abandoned == 0 && rig.player.scheduled.count == 1)
        #expect(!ready.store.replyFrames.contains { if case .audio = $0.frame.payload { true } else { false } })
        await ready.store.disconnect(host)
    }
}

@MainActor
struct ReplyPlaybackRecoveryTests {
    @Test func independentStopAfterPrivacyEntryStillStopsTheSharedPlayer() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let rig = PausedReplyRig(), playback = rig.controller
        ready.store.wireReplyPlayback(playback)
        try await ready.socket.push(.duckMode(on: true, reason: "voice"))
        try await ready.socket.push(.stopPlayback)
        try await ready.socket.push(.mediaMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in ready.store.mediaMode[ready.endpoint.id]?.reason == "voice" }
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: "other"))
        try await ready.socket.push(.stopPlayback)
        try await waitUntil { @MainActor in rig.player.cancelCount == 1 }
        await ready.store.remove(ready.endpoint.id)
        #expect(!playback.privateEndpoints.contains(ready.endpoint.id))
    }

    @Test func laterTurnSurvivesDelayedStopAfterPromotedTurnFinishes() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let rig = PausedReplyRig(), playback = rig.controller, later = idleReply()
        ready.store.wireReplyPlayback(playback)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: false, byte: 1, endpoint: ready.endpoint.id))
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 2, endpoint: "other"))
        playback.ingest(idleAudio(later, sequence: 0, final: true, byte: 3, endpoint: "other"))
        try await ready.socket.push(.duckMode(on: true, reason: "voice"))
        try await waitUntil { @MainActor in ready.store.privacySwitch(ready.endpoint.id).isPrivate }
        try await rig.player.playNext()
        try await ready.socket.push(.stopPlayback)
        try await ready.socket.push(.duckMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in !ready.store.privacySwitch(ready.endpoint.id).isPrivate }
        #expect(playback.activeKey?.replyID == later.id && rig.player.cancelCount == 1)
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [2, 3])
        await ready.store.disconnect(ready.endpoint.id)
    }

    @Test(arguments: [true, false])
    func snapshotOnlyHoldEndsWithItsConnectionOrAnotherHolder(drop: Bool) async throws {
        let rig = try AmbientReconnectRig(), player = PausedReplyRig()
        let playback = player.controller, host = rig.endpoint.id
        rig.store.wireReplyPlayback(playback)
        try await rig.start()
        try await rig.drop()
        rig.capabilities.append(ModeSnapshot.capability)
        try await rig.reconnect(selectTarget: false, mode: .duckMode(on: true))
        #expect(playback.privateEndpoints.contains(host))
        if drop {
            try await waitUntil { try await rig.selectionPing(after: 0) != nil }
            try await rig.drop()
            try await rig.reconnect(selectTarget: false, mode: .duckMode(on: false))
        } else {
            try await rig.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
            try await rig.socket.push(.mediaMode(on: false, reason: "voice"))
            try await waitUntil { @MainActor in rig.store.mediaMode[host]?.reason == "voice" }
        }
        #expect(!playback.privateEndpoints.contains(host))
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: host))
        #expect(playback.canReplayLatest)
        await rig.close()
    }

    @Test func anotherDevicesHoldDoesNotRetirePublicAudio() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let rig = PausedReplyRig(), playback = rig.controller, host = ready.endpoint.id
        ready.store.wireReplyPlayback(playback)
        try await ready.socket.push(.duckMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in ready.store.duckMode[host]?.on == false }
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: host))
        try await ready.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        try await ready.socket.push(.mediaMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in ready.store.mediaMode[host]?.reason == "voice" }
        #expect(!playback.privateEndpoints.contains(host) && playback.canReplayLatest)
        try await rig.player.playNext()
        #expect(rig.player.cancelCount == 0)
        await ready.store.disconnect(host)
    }

    @Test func explicitPrivacyStopReleasesTheRetiredPlayersPause() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let rig = PausedReplyRig(), playback = rig.controller, host = ready.endpoint.id
        ready.store.wireReplyPlayback(playback)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: host))
        playback.togglePause()
        try await ready.socket.push(.duckMode(on: true, reason: "voice"))
        try await waitUntil { @MainActor in playback.privateEndpoints.contains(host) }
        #expect(playback.isPaused && rig.player.pending.isEmpty)
        try await ready.socket.push(.stopPlayback)
        try await waitUntil { @MainActor in !playback.isPaused }
        #expect(playback.privateEndpoints.contains(host) && !playback.canReplayLatest)
        await ready.store.disconnect(host)
    }

    @Test(arguments: [true, false])
    func offSnapshotDuringPrivateRecoveryCannotReopenPlayback(refresh: Bool) async throws {
        let rig = try AmbientReconnectRig(), player = PausedReplyRig()
        let playback = player.controller, host = rig.endpoint.id
        rig.store.wireReplyPlayback(playback)
        try await rig.start()
        try await rig.confirmInitialPrivacy()
        try await rig.drop()
        rig.capabilities.append(ModeSnapshot.capability)
        if refresh {
            var refreshed = rig.endpoint
            refreshed.url = try #require(URL(string: "ws://127.0.0.1:18765"))
            rig.socket = ScriptedSocket()
            await rig.connector.enqueue(.socket(rig.socket), for: refreshed.url)
            await rig.store.upsert(refreshed)
            try await rig.handshake(rig.socket, mode: .duckMode(on: false))
        } else {
            try await rig.reconnect(selectTarget: false, mode: .duckMode(on: false))
        }
        #expect(playback.privateEndpoints.contains(host))
        let first = idleReply()
        playback.ingest(idleAudio(first, sequence: 0, final: true, byte: 1, endpoint: host))
        try await rig.confirmAutomaticSelection()
        try await waitUntil {
            try await rig.socket.sentFrames().contains { $0.payload == .control(.setPrivacy(on: true)) }
        }
        let second = idleReply()
        playback.ingest(idleAudio(second, sequence: 0, final: true, byte: 2, endpoint: host))
        #expect(player.player.scheduled.isEmpty && playback.archive.bytes == 0)
        try await rig.socket.push(.duckMode(on: true, reason: "device"))
        try await waitUntil { @MainActor in rig.store.privacySwitch(host).isPrivate }
        #expect(playback.privateEndpoints.contains(host) && playback.archive.bytes == 0)
        await rig.close()
    }

    @Test func promotedHeadMissingFrameZeroSurvivesDelayedPrivacyStop() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let rig = PausedReplyRig(), playback = rig.controller, other = idleReply()
        ready.store.wireReplyPlayback(playback)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: false, byte: 1, endpoint: ready.endpoint.id))
        playback.ingest(idleAudio(other, sequence: 1, final: true, byte: 3, endpoint: "other"))
        try await ready.socket.push(.duckMode(on: true, reason: "voice"))
        try await waitUntil { @MainActor in ready.store.privacySwitch(ready.endpoint.id).isPrivate }
        #expect(playback.activeKey == nil && playback.queue.first?.replyID == other.id)
        playback.ingest(idleAudio(other, sequence: 0, final: false, byte: 2, endpoint: "other"))
        try await ready.socket.push(.stopPlayback)
        try await ready.socket.push(.duckMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in !ready.store.privacySwitch(ready.endpoint.id).isPrivate }
        #expect(playback.activeKey?.replyID == other.id && rig.player.cancelCount == 1)
        try await rig.player.playNext()
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [2, 3])
        await ready.store.disconnect(ready.endpoint.id)
    }
}
