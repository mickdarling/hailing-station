import Foundation
@testable import HailCore
import HailProtocol
import Testing

@MainActor
struct ReplyPlaybackPrivacyTests {
    @Test func privacyRetiresReplayAndPendingAudioWithoutRetransmission() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let (store, socket, host) = (ready.store, ready.socket, ready.endpoint.id)
        let rig = PausedReplyRig(), playback = rig.controller
        store.wireReplyPlayback(playback)
        let reply = idleReply(), pending = idleReply()
        let sent = try await socket.sentFrames()
        try await socket.push(FrameCoding.encode(idleAudio(reply, sequence: 0, final: true, byte: 1).frame))
        try await waitUntil { @MainActor in playback.canReplayLatest }
        try await rig.player.playNext()
        let id = try #require(playback.latest?.id)
        playback.replay(for: id)
        let stale = try #require(rig.player.pending.first?.completion)
        try await socket.push(FrameCoding.encode(firstAudioText(pending).frame))
        try await socket.push(.duckMode(on: true, reason: "voice"))
        try await waitUntil { @MainActor in store.privacySwitch(host).isPrivate }
        #expect(!playback.hasReplay(for: id) && rig.player.pending.isEmpty)
        #expect(playback.firstAudio.isEmpty && playback.archive.bytes == 0)
        playback.togglePause()
        playback.toggleMute()
        #expect(store.privacySwitch(host).isPrivate && store.privacyBlocksCapture(host))
        playback.togglePause()
        playback.toggleMute()
        try await sendLateAudio([reply, pending], on: socket)
        let privateClip = idleReply()
        try await socket.push(FrameCoding.encode(firstAudioText(privateClip).frame))
        try await socket.push(.duckMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedNotPrivate }
        try await sendLateAudio([reply, pending, privateClip], on: socket)
        try await verifyExit(ready, rig: rig, replayID: id, stale: stale)
        #expect(try await socket.sentFrames() == sent)
        await store.disconnect(host)
    }

    private func sendLateAudio(_ replies: [ReplyDescriptor], on socket: ScriptedSocket) async throws {
        for reply in replies {
            try await socket.push(FrameCoding.encode(idleAudio(reply, sequence: 0, final: true, byte: 9).frame))
        }
    }

    private func verifyExit(_ ready: HostConnectionStoreAmbientBindingTests.ReadyStore,
                            rig: PausedReplyRig, replayID: String, stale: @MainActor () -> Void) async throws {
        let (store, host, playback) = (ready.store, ready.endpoint.id, rig.controller)
        let fresh = idleReply()
        // Ordered receipt of fresh text proves the receive loop already processed both late frames.
        try await ready.socket.push(FrameCoding.encode(firstAudioText(fresh).frame))
        try await waitUntil { @MainActor in playback.firstAudio.count == 1 }
        playback.replay(for: replayID)
        playback.replayLatest()
        #expect(playback.archive.bytes == 0 && playback.queue.isEmpty && rig.player.pending.isEmpty)
        #expect(!store.replyFrames.contains { if case .audio = $0.frame.payload { true } else { false } })
        #expect(rig.player.scheduled.map(\.bytes.first) == [1, 1])
        try await ready.socket.push(FrameCoding.encode(idleAudio(fresh, sequence: 0, final: true, byte: 2).frame))
        try await waitUntil { @MainActor in playback.activeKey?.replyID == fresh.id }
        stale()
        #expect(playback.activeKey?.replyID == fresh.id)
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [1, 2])
        #expect(playback.archive.keys.map(\.replyID) == [fresh.id])
        playback.toggleMute()
        playback.togglePause()
        #expect(!store.privacyBlocksCapture(host) && store.privacySwitch(host).shown == .confirmedNotPrivate)
        #expect(!playback.isCaptureSuppressed)
    }

    @Test(arguments: [false, true])
    func confirmedPrivacyStopProtectsPromotedHostAndAllowsUncachedStatusCues(sidecar: Bool) async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let (store, socket, host) = (ready.store, ready.socket, ready.endpoint.id)
        let rig = PausedReplyRig(), playback = rig.controller
        store.wireReplyPlayback(playback)
        let first = idleReply(), other = idleReply(), cue = idleReply()
        playback.ingest(idleAudio(first, sequence: 0, final: false, byte: 1, endpoint: host))
        playback.ingest(idleAudio(other, sequence: 0, final: true, byte: 2, endpoint: "other"))
        try await socket.push(.duckMode(on: true, reason: "device"))
        try await socket.push(.stopPlayback)
        if sidecar { try await socket.push(FrameCoding.encode(firstAudioText(cue).frame)) }
        try await socket.push(FrameCoding.encode(idleAudio(cue, sequence: 0, final: true, byte: 3).frame))
        var agent = idleReply()
        agent.requestID = UUID()
        try await sendLateAudio([first, cue, agent], on: socket)
        let status = idleReply()
        try await socket.push(FrameCoding.encode(idleAudio(status, sequence: 0, final: true, byte: 4).frame))
        try await waitUntil { @MainActor in playback.queue.last?.replyID == status.id }
        #expect(playback.activeKey?.replyID == other.id && rig.player.cancelCount == 1)
        try await rig.player.playNext()
        try await rig.player.playNext()
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [2, 3, 4])
        #expect(playback.archive.keys.map(\.replyID) == [other.id])
        #expect(rig.player.pending.isEmpty)
        await store.disconnect(host)
    }

    @Test(arguments: [false, true])
    func queuedPrivateCueIsRetiredOnRemovalOrExit(remove: Bool) async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let (store, socket, host) = (ready.store, ready.socket, ready.endpoint.id)
        let rig = PausedReplyRig(), playback = rig.controller
        store.wireReplyPlayback(playback)
        playback.togglePause()
        try await socket.push(.duckMode(on: true, reason: "voice"))
        try await socket.push(.stopPlayback)
        let cue = idleReply()
        try await socket.push(FrameCoding.encode(idleAudio(cue, sequence: 0, final: true, byte: 3).frame))
        try await waitUntil { @MainActor in playback.queue.first?.replyID == cue.id }
        if remove {
            await store.remove(host)
        } else {
            try await socket.push(.duckMode(on: false, reason: "voice"))
            try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedNotPrivate }
            await store.disconnect(host)
        }
        playback.togglePause()
        #expect(rig.player.scheduled.isEmpty && playback.queue.isEmpty && playback.archive.bytes == 0)
    }

    @Test func restoredPrivateStatusNeedsNoStopAndReentryRetiresHeldCues() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let (store, socket, host) = (ready.store, ready.socket, ready.endpoint.id)
        let rig = PausedReplyRig(), playback = rig.controller
        store.wireReplyPlayback(playback)
        playback.pausedAudioBudget = .init(seconds: 5, bytes: 60_000)
        playback.togglePause()
        try await socket.push(.duckMode(on: true, reason: "device"))
        let status = idleReply(), overflow = idleReply(), replacement = idleReply()
        try await socket.push(FrameCoding.encode(idleAudio(status, sequence: 0, final: true, byte: 1).frame))
        try await socket.push(FrameCoding.encode(idleAudio(overflow, sequence: 0, final: true, byte: 2).frame))
        let overflowKey = ReplyStreamKey(endpointID: host, replyID: overflow.id)
        try await waitUntil { @MainActor in playback.completed.contains(overflowKey) }
        #expect(playback.queue.map(\.replyID) == [status.id])
        #expect(playback.retainedPausedAudio.bytes == 60_000)
        try await socket.push(.stopPlayback)
        try await socket.push(FrameCoding.encode(idleAudio(replacement, sequence: 0, final: true, byte: 3).frame))
        try await waitUntil { @MainActor in playback.queue.first?.replyID == replacement.id }
        playback.togglePause()
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [3] && playback.archive.bytes == 0)
        await store.disconnect(host)
    }
}

extension ReplyPlaybackPrivacyTests {
    @Test func privacyStopCancelsAnotherHostAlreadyPlayingAtEntry() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let rig = PausedReplyRig(), playback = rig.controller
        ready.store.wireReplyPlayback(playback)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: "other"))
        try await ready.socket.push(.duckMode(on: true, reason: "device"))
        try await waitUntil { @MainActor in ready.store.privacySwitch(ready.endpoint.id).isPrivate }
        #expect(playback.activeKey?.endpointID == "other")
        try await ready.socket.push(.stopPlayback)
        try await waitUntil { @MainActor in rig.player.cancelCount == 1 }
        #expect(playback.activeKey == nil && rig.player.pending.isEmpty)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 2, endpoint: "other"))
        try await ready.socket.push(.duckMode(on: true, reason: "voice"))
        try await ready.socket.push(.stopPlayback)
        try await waitUntil { @MainActor in rig.player.cancelCount == 2 }
        await ready.store.disconnect(ready.endpoint.id)
    }

    @Test func localPrivacyIntentClearsBeforeConfirmationAndDoesNotArchivePrivateClips() async throws {
        let ready = try await HostConnectionStoreAmbientBindingTests().readyStore(
            capabilities: ["receive_replies", DuckMode.privacySwitchCapability])
        let (store, host) = (ready.store, ready.endpoint.id)
        let rig = PausedReplyRig(), playback = rig.controller
        store.wireReplyPlayback(playback)
        let reply = idleReply()
        playback.ingest(idleAudio(reply, sequence: 0, final: true, byte: 1, endpoint: host))
        try await store.setPrivacy(on: true, host: host)
        #expect(store.privacySwitch(host).pending && !playback.canReplayLatest)
        #expect(rig.player.cancelCount == 1)
        var agent = idleReply()
        agent.requestID = UUID()
        playback.ingest(idleAudio(agent, sequence: 0, final: true, byte: 2, endpoint: host))
        let short = idleReply()
        playback.ingest(idleAudio(short, sequence: 0, final: true, byte: 3, endpoint: host))
        #expect(rig.player.pending.isEmpty && rig.player.played.isEmpty)
        try await ready.socket.push(.duckMode(on: true, reason: "device"))
        try await ready.socket.push(.duckMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedNotPrivate }
        playback.ingest(idleAudio(short, sequence: 0, final: true, byte: 4, endpoint: host))
        #expect(rig.player.scheduled.map(\.bytes.first) == [1])
        #expect(playback.archive.bytes == 0)
        await store.disconnect(host)
    }
}
