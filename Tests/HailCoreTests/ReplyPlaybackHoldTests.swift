import Foundation
@testable import HailCore
import Testing

@MainActor
struct ReplyPlaybackHoldTests {
    @Test(arguments: [false, true])
    func overlappingSourcesKeepEveryFrameInFIFO(dictationEndsFirst: Bool) {
        let rig = IdleRig(), playback = rig.controller
        let first = idleReply(), second = idleReply()
        playback.setHold(.ownerAmbientSpeech, active: true)
        playback.beginCaptureSuppression()
        playback.setHold(.externalDictation, active: true)
        playback.ingest(idleAudio(first, sequence: 1, final: true, byte: 2))
        playback.ingest(idleAudio(second, sequence: 0, final: true, byte: 3))
        playback.ingest(idleAudio(first, sequence: 0, final: false, byte: 1))
        playback.endCaptureSuppression()
        let early: ReplyPlaybackHold = dictationEndsFirst ? .externalDictation : .ownerAmbientSpeech
        playback.setHold(early, active: false)
        playback.setHold(early, active: false)
        rig.advance(by: .seconds(45))
        #expect(rig.player.scheduled.isEmpty && rig.abandoned == 0)
        playback.setHold(dictationEndsFirst ? .ownerAmbientSpeech : .externalDictation, active: false)
        #expect(rig.player.scheduled.map(\.bytes.first) == [1, 2])
        rig.player.completeReply()
        #expect(rig.player.scheduled.map(\.bytes.first) == [1, 2, 3])
        rig.player.completeReply()
        #expect(playback.queue.isEmpty && rig.liveDeadlineCount == 0)
    }

    @Test func firstAudioBudgetFreezesAcrossOverlapsAndNewClaims() throws {
        let rig = IdleRig(), playback = rig.controller
        let old = idleReply(), fresh = idleReply(), arrived = idleReply()
        playback.ingest(firstAudioText(old))
        rig.advance(by: .seconds(15))
        playback.beginCaptureSuppression()
        rig.advance(by: .seconds(610))
        playback.setHold(.externalDictation, active: true)
        playback.ingest(firstAudioText(fresh, endpoint: "other"))
        playback.ingest(firstAudioText(arrived, endpoint: "third"))
        playback.endCaptureSuppression()
        rig.advance(by: .seconds(30))
        playback.firstAudioDeadlinePassed(for: try #require(playback.firstAudio.keys.first { $0.replyID == old.id }))
        playback.ingest(idleAudio(arrived, sequence: 0, final: true, byte: 7, endpoint: "third"))
        #expect(rig.abandoned == 0 && rig.player.scheduled.isEmpty)
        playback.setHold(.externalDictation, active: false)
        rig.advance(by: .seconds(4))
        #expect(rig.abandoned == 0 && rig.player.scheduled.count == 1)
        rig.advance(by: .seconds(1))
        #expect(rig.abandoned == 1 && rig.status(of: old) == ReplyPlaybackController.abandonedStatus)
        rig.advance(by: .seconds(15))
        #expect(rig.abandoned == 2 && rig.status(of: fresh) == ReplyPlaybackController.abandonedStatus)
    }

    @Test func expiryCannotReleaseAnotherSourceOrRearmUntilInactive() {
        let rig = IdleRig(), playback = rig.controller
        playback.holdState.maximum = .seconds(3)
        playback.setHold(.externalDictation, active: true)
        rig.advance(by: .seconds(10))
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1))
        rig.advance(by: .seconds(2))
        playback.setHold(.externalDictation, active: true)
        playback.setHold(.ownerAmbientSpeech, active: true)
        rig.advance(by: .seconds(1))
        #expect(playback.holds == [.ownerAmbientSpeech] && rig.player.scheduled.isEmpty)
        playback.setHold(.externalDictation, active: true)
        rig.advance(by: .seconds(2))
        #expect(rig.player.scheduled.count == 1 && playback.holds.isEmpty)
        rig.player.completeReply()
        playback.setHold(.externalDictation, active: false)
        playback.setHold(.externalDictation, active: true)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 2))
        #expect(rig.player.scheduled.count == 1)
        playback.beginCaptureSuppression()
        rig.advance(by: .seconds(4))
        #expect(playback.holds == [.tapToTalk] && rig.player.scheduled.count == 1)
        playback.endCaptureSuppression()
        #expect(rig.player.scheduled.count == 2)
    }

    @Test func forcedTapReleaseAndUserPauseSurviveOtherHolds() {
        let rig = PausedReplyRig(), playback = rig.controller
        rig.ingest(idleReply(), byte: 1)
        playback.beginCaptureSuppression()
        playback.setHold(.externalDictation, active: true)
        playback.endCaptureSuppression(resumingPlayback: false)
        playback.setHold(.externalDictation, active: false)
        #expect(playback.isPaused && rig.player.paused && rig.player.resumeCount == 0)
        playback.resumePlayback()
        playback.setHold(.ownerAmbientSpeech, active: true)
        playback.togglePause()
        playback.setHold(.ownerAmbientSpeech, active: false)
        #expect(playback.isPaused && rig.player.paused && rig.player.resumeCount == 1)
    }

    @Test func stackedTalkUpdatesStatusImmediately() {
        let rig = IdleRig(), playback = rig.controller
        playback.setHold(.ownerAmbientSpeech, active: true)
        playback.beginCaptureSuppression()
        #expect(playback.status == "Paused while listening")
        playback.endCaptureSuppression()
        #expect(playback.status == "Waiting for you to finish")
    }

    @Test func stopRetiresHeldAudioAndTextEvenAfterTheTimerWakes() {
        let rig = IdleRig(), playback = rig.controller
        let stopped = idleReply(), pending = idleReply()
        playback.setHold(.externalDictation, active: true)
        playback.ingest(firstAudioText(pending))
        playback.ingest(idleAudio(stopped, sequence: 0, final: false, byte: 1))
        playback.stopPlayback(from: nil)
        rig.advance(by: .seconds(130))
        playback.ingest(idleAudio(stopped, sequence: 1, final: true, byte: 2))
        playback.ingest(idleAudio(pending, sequence: 0, final: true, byte: 3))
        #expect(rig.player.scheduled.isEmpty && rig.abandoned == 0)
    }
}

extension ReplyPlaybackHoldTests {
    @Test(arguments: [false, true])
    func deliberateReplayDoesNotReleaseTheHeldFIFO(segmented: Bool) throws {
        let rig = IdleRig(), playback = rig.controller
        playback.segmentSettings = ReplySegmentSettings()
        let replay = idleReply(), queued = idleReply()
        if segmented {
            playback.ingest(segmentAudio(replay, sequence: 0))
            rig.player.completeReply()
            rig.advance(by: .seconds(1.5))
        }
        playback.ingest(idleAudio(replay, sequence: segmented ? 1 : 0, final: true, byte: 2))
        rig.player.completeReply()
        playback.setHold(.externalDictation, active: true)
        playback.ingest(idleAudio(queued, sequence: 0, final: true, byte: 3))
        playback.beginCaptureSuppression()
        playback.replayLatest()
        #expect(!playback.canReplayLatest && playback.activeKey == nil)
        playback.endCaptureSuppression()
        #expect(playback.canReplayLatest)
        playback.replayLatest()
        try #require(playback.activeKey?.replyID == replay.id)
        if segmented {
            rig.player.completeReply()
            rig.advance(by: .seconds(1.5))
        }
        rig.player.completeReply()
        #expect(playback.activeKey == nil && playback.isCaptureSuppressed)
        #expect(rig.player.scheduled.last?.bytes.first == 2)
        playback.setHold(.externalDictation, active: false)
        #expect(rig.player.scheduled.last?.bytes.first == 3)
    }

    @Test(arguments: [false, true])
    func automaticHoldResumesArchivedReplayAt120Seconds(keepReservation: Bool) async throws {
        let clock = IdleRig(), rig = PausedReplyRig(), reply = idleReply()
        let playback = rig.controller
        playback.idleNow = clock.controller.idleNow
        playback.idleScheduler = clock.controller.idleScheduler
        rig.ingest(reply, byte: 1)
        try await rig.player.playNext()
        playback.replayLatest()
        try #require(playback.activeKey?.replyID == reply.id)
        // Replay normally reserves the FIFO head. Its failsafe must also work with only the player active.
        if !keepReservation { playback.queue.removeAll() }
        playback.setHold(.externalDictation, active: true)
        #expect(rig.player.paused && clock.liveDeadlineCount == 1)
        clock.advance(by: .seconds(119))
        #expect(rig.player.paused && rig.player.resumeCount == 0)
        clock.advance(by: .seconds(1))
        #expect(playback.holds.isEmpty && rig.player.resumeCount == 1)
        try await rig.player.playNext()
        #expect(playback.activeKey == nil && clock.liveDeadlineCount == 0)
    }

    @Test func archivedReplayDuringAmbientHoldArmsLimitWithoutBlockingReplay() {
        let rig = IdleRig(), playback = rig.controller
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1))
        rig.player.completeReply()
        playback.setHold(.ownerAmbientSpeech, active: true)
        #expect(rig.liveDeadlineCount == 0)
        playback.replayLatest()
        #expect(playback.isReplyAudioOutputBusy && rig.liveDeadlineCount == 1)
        rig.player.completeReply()
        #expect(playback.isCaptureSuppressed)
        rig.advance(by: .seconds(120))
        #expect(playback.holds.isEmpty && rig.liveDeadlineCount == 0)
    }
}
