import HailProtocol
import Testing
@testable import HailCore

@MainActor
struct HandoffReplayTests {
    @Test(arguments: [false, true])
    func routeFlushAdvancesOnlyTheScheduledTurnDuringReplay(replayFinished: Bool) async throws {
        let graph = HandoffGraph()
        let player = PCM16AudioPlayer(retiring: graph, activate: {})
        let playback = ReplyPlaybackController(player: player)
        let replay = idleReply(), live = idleReply(), next = idleReply()
        playback.ingest(idleAudio(replay, sequence: 0, final: true, byte: 1))
        graph.drain()
        playback.replayLatest()
        let replayBuffers = graph.pending.count
        playback.ingest(idleAudio(live, sequence: 0, final: true, byte: 2))
        playback.ingest(idleAudio(next, sequence: 0, final: true, byte: 3))
        try #require(playback.playbackOrder.map(\.replyID) == [replay.id])
        try #require(playback.queue.map(\.replyID) == [replay.id, live.id, next.id])
        try #require(replayBuffers > 0 && graph.pending.count == replayBuffers)
        if replayFinished { graph.playFirst(replayBuffers) }
        let promoted = replayFinished ? next.id : live.id
        let late = graph.pending
        graph.borrowed = true
        player.route(through: nil)
        try await waitUntil { @MainActor in playback.activeKey?.replyID == promoted }
        for callback in late { callback() }
        #expect(playback.playbackOrder.map(\.replyID) == [promoted])
        graph.drain()
        #expect(playback.activeKey == nil && playback.queue.isEmpty)
    }

    // The controller serializes Replay. The renderer itself also accepts multiple scheduled finals.
    @Test(arguments: [false, true])
    func rendererPreservesEachFinalAcrossRouteFlush(firstFinished: Bool) async throws {
        let graph = HandoffGraph()
        let player = PCM16AudioPlayer(retiring: graph, activate: {})
        let first = idleAudio(idleReply(), sequence: 0, final: true, byte: 1)
        let second = idleAudio(idleReply(), sequence: 0, final: true, byte: 2)
        guard case .audio(let one) = first.frame.payload, case .audio(let two) = second.frame.payload else {
            Issue.record("Expected two final audio payloads")
            return
        }
        var completions = [Int]()
        try player.replaceQueue(with: [one]) { completions.append(1) }
        let count = graph.pending.count
        try player.schedule(two) { completions.append(2) }
        if firstFinished { graph.playFirst(count) }
        let late = graph.pending
        graph.borrowed = true
        player.route(through: nil)
        try await waitUntil { @MainActor in completions.count == 2 }
        for callback in late { callback() }
        #expect(completions == [1, 2])
    }
}
