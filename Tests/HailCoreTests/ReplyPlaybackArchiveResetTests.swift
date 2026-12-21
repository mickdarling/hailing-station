import HailProtocol
import Testing
@testable import HailCore

@MainActor
struct ReplyPlaybackArchiveResetTests {
    @Test func clearingOnlyTheIdleOwnerReleasesPause() async throws {
        let rig = PausedReplyRig(), playback = rig.controller
        rig.ingest(idleReply(), byte: 1)
        try await rig.player.playNext()
        let owner = try #require(playback.lastKey)
        playback.togglePause()
        playback.resetPlayback(for: "other")
        #expect(playback.isPaused && playback.ownsPlayback(for: owner.presentationID))
        playback.resetPlayback(for: owner.endpointID)
        #expect(!playback.isPaused && !rig.player.paused && playback.playbackOwnerID == nil)
        #expect(playback.status == "Ready for replies")
        rig.ingest(idleReply(), byte: 2)
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [1, 2])
    }

    @Test func clearingLatestPreservesAnotherHostsQueuedPause() async throws {
        let rig = PausedReplyRig(), playback = rig.controller
        rig.ingest(idleReply(), byte: 1)
        try await rig.player.playNext()
        playback.togglePause()
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 2, endpoint: "other"))
        playback.resetPlayback(for: "main")
        #expect(playback.isPaused && rig.player.pending.isEmpty)
        playback.togglePause()
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [1, 2])
    }

    @Test func privacyCancelsOlderReplayAndClearsBothRepliesOnOneHost() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let rig = PausedReplyRig(), playback = rig.controller
        let host = ready.endpoint.id
        ready.store.wireReplyPlayback(playback)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: host))
        try await rig.player.playNext()
        let older = try #require(playback.latest?.id)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 2, endpoint: host))
        try await rig.player.playNext()
        let newer = try #require(playback.latest?.id)
        playback.replay(for: older)
        #expect(playback.livePlaybackOwnerID == older && playback.lastKey?.presentationID == newer)
        let stale = try #require(rig.player.pending.first?.completion)
        try await ready.socket.push(.duckMode(on: true, reason: "voice"))
        try await waitUntil { @MainActor in ready.store.privacySwitch(host).isPrivate }
        #expect(playback.archive.bytes == 0 && !playback.hasReplay(for: older) && !playback.hasReplay(for: newer))
        stale()
        playback.replay(for: older)
        playback.replayLatest()
        #expect(playback.playbackOwnerID == nil && rig.player.pending.isEmpty)
        #expect(rig.player.scheduled.map(\.bytes.first) == [1, 2, 1])
        await ready.store.disconnect(host)
    }
}
