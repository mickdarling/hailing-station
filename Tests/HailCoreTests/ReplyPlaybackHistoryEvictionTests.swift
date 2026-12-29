import Foundation
@testable import HailCore
import HailProtocol
import Testing
#if os(macOS)
import AppKit
import SwiftUI
#endif

@MainActor
struct ReplyPlaybackHistoryEvictionTests {
    @Test func evictingThePlayingRowKeepsTheCursorAndQueuePausedUntilResume() async throws {
        let rig = PausedReplyRig(), log = ConversationLog(), first = idleReply()
        let text = firstAudioText(first)
        log.noteReply(text)
        rig.controller.ingest(text)
        rig.ingest(first, final: false, byte: 1)
        rig.ingest(first, sequence: 1, byte: 2)
        try await rig.player.playNext()
        rig.controller.togglePause()
        try evictReply(from: log, playback: rig.controller)
        rig.ingest(idleReply(), byte: 3)
        #expect(rig.controller.isPaused && rig.player.paused)
        #expect(rig.player.pending.map(\.payload.bytes.first) == [2])

        rig.controller.resumePlayback()
        rig.controller.resumePlayback() // A second delivered tap cannot pause the reply again.
        #expect(!rig.controller.isPaused && rig.player.resumeCount == 1)
        try await rig.player.playNext()
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [1, 2, 3])
        #expect(rig.controller.queue.isEmpty && rig.player.cancelCount == 0)
    }

    @Test(arguments: [false, true])
    func idlePauseNeverReactivatesAnEmptyPlayerAfterEviction(queued: Bool) async throws {
        let rig = PausedReplyRig(), log = ConversationLog(), first = idleReply()
        log.noteReply(firstAudioText(first))
        rig.ingest(first, byte: 1)
        try await rig.player.playNext()
        rig.controller.togglePause()
        try evictReply(from: log, playback: rig.controller)
        #expect(rig.controller.livePlaybackOwnerID == nil)
        if queued { rig.ingest(idleReply(), byte: 2) }
        #expect(rig.controller.isPaused && rig.player.pending.isEmpty)

        rig.controller.togglePause()
        #expect(!rig.controller.isPaused && rig.player.resumeCount == 0)
        if !queued {
            #expect(rig.controller.status == "Ready for replies")
            rig.ingest(idleReply(), byte: 2)
        }
        try await rig.player.playNext()
        #expect(rig.player.played.map(\.bytes.first) == [1, 2])
    }

    private func playbackWithRouteFailure(_ graph: HandoffGraph) -> ReplyPlaybackController {
        let player = PCM16AudioPlayer(retiring: graph, activate: {
            guard graph.retiring else { return }
            graph.retiring = false
            throw CancellationError()
        })
        return ReplyPlaybackController(player: player)
    }

    @Test func failedRouteReactivationCannotLeaveTheQueuePaused() throws {
        let graph = HandoffGraph(), log = ConversationLog(), first = idleReply(), next = idleReply()
        let playback = playbackWithRouteFailure(graph)
        log.noteReply(firstAudioText(first))
        playback.ingest(idleAudio(first, sequence: 0, final: true, byte: 1))
        let original = try #require(playback.latest)
        let stale = try #require(graph.pending.last)
        playback.togglePause()
        try evictReply(from: log, playback: playback)
        playback.ingest(idleAudio(next, sequence: 0, final: true, byte: 2))
        graph.retiring = true
        playback.resumePlayback()
        #expect(!playback.isPaused && graph.isPlaying)
        #expect(playback.status(for: original) == "Playback could not resume")
        #expect(playback.hasReplay(for: original.id))
        #expect(playback.activeKey?.replyID == next.id)
        stale()
        #expect(playback.activeKey?.replyID == next.id)
        graph.drain()
        #expect(playback.queue.isEmpty)
    }

    @Test(arguments: [false, true])
    func failedResumeReportsOnlyLostLiveAudioAndPlaysNextReply(replay: Bool) throws {
        let graph = HandoffGraph(), first = idleReply(), next = idleReply()
        let playback = playbackWithRouteFailure(graph)
        playback.ingest(idleAudio(first, sequence: 0, final: false, byte: 1))
        let reply = try #require(playback.latest)
        playback.ingest(idleAudio(first, sequence: 1, final: replay, byte: 2))
        if replay {
            graph.drain()
            try #require(playback.status(for: reply) == "Played")
            playback.replay(for: reply.id)
        }
        try #require(graph.pending.count > 1)
        graph.playFirst(graph.pending.count - 1)
        playback.togglePause()
        playback.ingest(idleAudio(next, sequence: 0, final: true, byte: 3))
        let queued = try #require(playback.latest)
        graph.retiring = true
        playback.resumePlayback()
        #expect(!playback.isPaused && playback.activeKey?.replyID == next.id)
        graph.drain()
        #expect(playback.queue.isEmpty && playback.status(for: queued) == "Played")
        #expect(playback.hasReplay(for: reply.id) == replay)
        #expect(playback.status(for: reply) == (replay ? "Playback could not resume" : "Playback failed"))
        #expect(playback.audioProblem(replyID: reply.id) == (replay ? nil : ReplyPlaybackController.audioCouldNotPlay))
    }

    @Test func resumingDuringCaptureClearsOnlyTheUserPause() async throws {
        let rig = PausedReplyRig(), log = ConversationLog(), first = idleReply()
        log.noteReply(firstAudioText(first))
        rig.ingest(first, byte: 1)
        rig.controller.togglePause()
        rig.controller.beginCaptureSuppression()
        rig.controller.toggleMute()
        try evictReply(from: log, playback: rig.controller)
        rig.controller.resumePlayback()
        #expect(!rig.controller.isPaused && rig.controller.isCaptureSuppressed)
        #expect(rig.controller.isMuted && rig.player.paused && rig.player.resumeCount == 0)
        rig.controller.endCaptureSuppression()
        #expect(rig.controller.isMuted && rig.player.resumeCount == 1)
        try await rig.player.playNext()
    }

    private func evictReply(from log: ConversationLog, playback: ReplyPlaybackController) throws {
        let row = try #require(log.entries.first)
        #expect(playback.controlsOwner(in: log.entries) == row.id)
        for _ in 0..<ConversationLog.limit {
            log.noteOverheard("Synthetic turn", owner: true, endpointID: row.endpointID, targetID: row.targetID)
        }
        #expect(log.entries.count == ConversationLog.limit)
        #expect(!log.entries.contains { $0.id == row.id })
        #expect(playback.controlsOwner(in: log.entries) == nil)
        #expect(playback.isPaused)
    }
}

#if os(macOS)
extension ReplyPlaybackHistoryEvictionTests {
    @Test(arguments: [320, 768], [DynamicTypeSize.large, .accessibility3])
    func resumeTargetsAndGlobalAction(width: Int, size: DynamicTypeSize) async throws {
        let rig = PausedReplyRig(), log = ConversationLog(), first = idleReply()
        log.noteReply(firstAudioText(first))
        rig.ingest(first, byte: 1)
        let reply = try #require(rig.controller.latest)
        rig.controller.togglePause()
        try evictReply(from: log, playback: rig.controller)
        let window = TestHostWindow(size: NSSize(width: width, height: 800))
        defer { window.close() }
        let host = NSHostingView(rootView: VStack {
            StationPlaybackResumeBar(resume: rig.controller.resumePlayback)
            TranscriptPlaybackActions(id: reply.id, playback: rig.controller)
            ReplyPlaybackView(reply: reply, playback: rig.controller)
        }
        .environment(\.dynamicTypeSize, size)
        .environment(\.accessibilityEnabled, true))
        window.mount(host)
        await render(host)
        var search = AudioSettingsAccessibilityTraversal()
        let indicator = search.find("station.playback-held", in: host)
        #expect(indicator != nil)
        try checkPauseTargets(in: host)
        let resume = try checkedButton("station.playback-resume", in: host)
        #expect(resume.accessibilityPerformPress?() == true)
        #expect(!rig.controller.isPaused && rig.player.resumeCount == 1)
        await render(host)
        try checkPauseTargets(in: host)
    }

    private func render(_ host: NSView) async {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func checkPauseTargets(in host: NSView) throws {
        _ = try checkedButton("station.transcript.pause", in: host)
        _ = try checkedButton("station.reply.pause", in: host)
    }

    private func checkedButton(_ id: String, in host: NSView) throws -> AnyObject {
        var search = AudioSettingsAccessibilityTraversal()
        // SwiftUI's virtual buttons implement the AX selectors without adopting NSAccessibilityProtocol.
        let node = search.find(id, in: host)
        let button = try #require(node) as AnyObject
        let frame = try #require(button.accessibilityFrame?())
        #expect(frame.width >= 44 && frame.height >= 44, "\(id)")
        return button
    }
}
#endif
