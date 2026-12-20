import Foundation
@testable import HailCore
import HailProtocol
import Observation
import Synchronization
import Testing

@MainActor
struct ReplyPlaybackArchiveTests {
    @Test func olderReplayOwnsControlsAndBudgetWithoutMovingLatest() async throws {
        let rig = PausedReplyRig(), first = idleReply(), second = idleReply()
        let playback = rig.controller
        rig.ingest(first, final: false, byte: 10)
        rig.ingest(first, sequence: 1, byte: 11)
        let older = try #require(playback.latest?.id)
        try await rig.player.playNext()
        try await rig.player.playNext()
        rig.ingest(second, byte: 20)
        let newer = try #require(playback.latest?.id)
        #expect(playback.hasReplay(for: older) && !playback.canReplay(for: older))
        playback.replay(for: older)
        #expect(playback.status == "Replay available when this reply finishes")
        try await rig.player.playNext()
        playback.beginCaptureSuppression()
        #expect(!playback.canReplay(for: older))
        playback.replay(for: older)
        #expect(rig.player.pending.isEmpty && playback.status == "Replay available after listening")
        playback.endCaptureSuppression()
        #expect(playback.canReplay(for: older) && playback.canReplay(for: newer))
        playback.replay(for: older)
        #expect(playback.ownsPlayback(for: older) && !playback.canReplayLatest)
        playback.togglePause()
        #expect(playback.retainedPausedAudio.bytes == 120_000)
        playback.togglePause()
        try await rig.player.playNext()
        try await rig.player.playNext()
        #expect(playback.ownsPlayback(for: newer))
        playback.replayLatest()
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [10, 11, 20, 10, 11, 20])
    }

    @Test func segmentedReplayRespectsMarkerAndLeavesNewerReplyLatest() throws {
        let rig = IdleRig(), first = idleReply(), second = idleReply()
        let playback = rig.controller
        playback.segmentSettings = ReplySegmentSettings()
        playback.ingest(segmentAudio(first, sequence: 0))
        playback.ingest(idleAudio(first, sequence: 1, final: true, byte: 2))
        let older = try #require(playback.latest?.id)
        rig.player.completeReply()
        rig.advance(by: .seconds(1.5))
        rig.player.completeReply()
        playback.ingest(idleAudio(second, sequence: 0, final: true, byte: 3))
        rig.player.completeReply()
        playback.replay(for: older)
        rig.player.completeReply()
        #expect(playback.segmentPause?.replyID == first.id)
        #expect(rig.player.scheduled.map(\.bytes.first) == [1, 2, 3, 1])
        rig.advance(by: .seconds(1.5))
        rig.player.completeReply()
        #expect(rig.player.scheduled.map(\.bytes.first) == [1, 2, 3, 1, 2])
        #expect(playback.lastKey?.replyID == second.id && playback.archive.bytes == 180_000)
    }

    @Test(arguments: [true, false])
    func oldestFirstByCountOrBytesWhileReplayKeepsItsTurn(byCount: Bool) async throws {
        let rig = PausedReplyRig(), playback = rig.controller
        playback.archive = ReplyReplayArchive(countLimit: byCount ? 2 : 10, byteLimit: byCount ? 500_000 : 120_000)
        let first = idleReply(), second = idleReply(), third = idleReply()
        rig.ingest(first, byte: 1)
        let older = try #require(playback.latest?.id)
        try await rig.player.playNext()
        rig.ingest(second, byte: 2)
        try await rig.player.playNext()
        playback.replay(for: older)
        rig.ingest(third, byte: 3)
        #expect(playback.canReplay(for: older) && playback.archive.bytes == 120_000)
        try await rig.player.playNext()
        #expect(!playback.hasReplay(for: older))
        #expect(playback.archive.keys.map(\.replyID) == [second.id, third.id])
        playback.replay(for: older)
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [1, 2, 1, 3])
        #expect(rig.player.cancelCount == 0 && playback.archive.bytes == 120_000)
    }

    @Test func oversizedReplyPlaysInFullButNeverArchivesAPrefix() async throws {
        let rig = PausedReplyRig(), reply = idleReply()
        rig.controller.archive = ReplyReplayArchive(byteLimit: 60_000)
        rig.ingest(idleReply(), byte: 0)
        let earlier = try #require(rig.controller.latest?.id)
        try await rig.player.playNext()
        rig.ingest(reply, final: false, byte: 1)
        rig.ingest(reply, sequence: 1, byte: 2)
        try await rig.player.playNext()
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [0, 1, 2])
        #expect(!rig.controller.canReplayLatest && rig.controller.archive.bytes == 60_000)
        #expect(rig.controller.canReplay(for: earlier))
    }
}

extension ReplyPlaybackArchiveTests {
    @Test func announcementCannotTakeAwayResumeFromTheLastReply() throws {
        let rig = IdleRig(), playback = rig.controller
        let event = idleAudio(idleReply(), sequence: 0, final: true, byte: 1)
        playback.ingest(event)
        let id = try #require(playback.latest?.id)
        rig.player.completeReply()
        playback.togglePause()
        guard case .audio(let clip) = event.frame.payload else {
            Issue.record("Missing clip")
            return
        }
        playback.enqueueAnnouncement([clip])
        #expect(playback.isPaused && playback.ownsPlayback(for: id))
        playback.togglePause()
        #expect(rig.player.scheduled.count == 2)
    }

    @Test func archivedUpdatesKeepTheirPolicyWithoutReducingLiveCapacity() throws {
        let rig = ProactivePlaybackRig()
        try rig.makeQuiet()
        rig.ingest(rig.audio())
        let id = try #require(rig.controller.latest?.id)
        rig.player.completeReply()
        rig.ingest(rig.audio(proactive: false))
        rig.player.completeReply()
        #expect(rig.controller.canReplay(for: id))
        rig.controller.togglePause()
        for _ in 0...ProactiveReplyPlaybackState.limit { rig.ingest(rig.audio()) }
        #expect(rig.controller.queue.count == ProactiveReplyPlaybackState.limit)
        rig.allowed = false
        rig.controller.togglePause()
        rig.controller.replay(for: id)
        #expect(!rig.controller.canReplay(for: id) && rig.controller.activeKey == nil)
    }

    @Test func audioOnlyHeadLeavesResumeOnTheVisibleSpokenRow() async throws {
        let rig = PausedReplyRig(), reply = idleReply()
        let log = ConversationLog()
        log.noteReply(firstAudioText(reply))
        rig.ingest(reply, byte: 1)
        try await rig.player.playNext()
        rig.controller.togglePause()
        rig.ingest(idleReply(), byte: 2)
        let entries = log.entries(endpointID: "main", targetID: reply.targetID)
        let entry = try #require(entries.first)
        #expect(rig.controller.controlsOwner(in: entries) == entry.id)
    }

    @Test(arguments: [Duration.milliseconds(151), .seconds(31)])
    func proactivePermitExpiryInvalidatesTheObservedReplayAction(after delay: Duration) throws {
        let rig = ProactivePlaybackRig()
        try rig.makeQuiet()
        rig.ingest(rig.audio())
        let id = try #require(rig.controller.latest?.id)
        rig.player.completeReply()
        let changed = Mutex(false)
        let available = withObservationTracking { rig.controller.canReplay(for: id) } onChange: {
            changed.withLock { $0 = true }
        }
        #expect(available)
        rig.advance(by: delay)
        let invalidated = changed.withLock { $0 }
        #expect(invalidated && !rig.controller.canReplay(for: id))
    }

    @Test func historicalReplayWaitsForTheLiveHeadMissingFrameZero() async throws {
        let rig = PausedReplyRig(), reply = idleReply(), playback = rig.controller
        rig.ingest(idleReply(), byte: 1)
        let id = try #require(playback.latest?.id)
        try await rig.player.playNext()
        rig.ingest(reply, sequence: 1, byte: 3)
        #expect(!playback.canReplay(for: id))
        playback.replay(for: id)
        #expect(playback.status == "Replay available when this reply finishes")
        #expect(rig.player.pending.isEmpty && playback.queue.first?.replyID == reply.id)
        rig.ingest(reply, final: false, byte: 2)
        #expect(rig.player.scheduled.map(\.bytes.first) == [1, 2, 3])
    }

    @Test func endpointResetDoesNotCancelAnotherHostsReplayOfTheSameUUID() async throws {
        let rig = PausedReplyRig(), reply = idleReply(), playback = rig.controller
        rig.ingest(reply, byte: 1)
        let older = try #require(playback.latest?.id)
        try await rig.player.playNext()
        playback.ingest(idleAudio(reply, sequence: 0, final: true, byte: 2, endpoint: "other"))
        let newer = try #require(playback.latest?.id)
        try await rig.player.playNext()
        playback.replay(for: older)
        playback.resetPlayback(for: "other")
        playback.ingest(idleAudio(reply, sequence: 0, final: true, byte: 3, endpoint: "other"))
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [1, 2, 1])
        #expect(playback.canReplay(for: older) && !playback.hasReplay(for: newer))
    }
}
