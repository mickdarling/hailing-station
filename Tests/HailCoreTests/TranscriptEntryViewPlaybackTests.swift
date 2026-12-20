#if os(macOS)
import AppKit
@testable import HailCore
import HailProtocol
import SwiftUI
import Testing

@MainActor
struct TranscriptEntryViewPlaybackTests {
    @Test func missingProactiveFrameZeroKeepsItsTurnDuringQuiet() throws {
        let rig = ProactivePlaybackRig()
        try rig.makeQuiet()
        rig.ingest(rig.audio(proactive: false))
        let id = try #require(rig.controller.latest?.id)
        rig.player.completeReply()
        let update = rig.audio()
        var frame = update.frame
        guard case .audio(var audio) = frame.payload else {
            Issue.record("Missing audio")
            return
        }
        audio.sequence = 1
        frame.payload = .audio(audio)
        rig.ingest(HostReplyEvent(endpointID: update.endpointID, frame: frame))
        #expect(!rig.controller.canReplay(for: id))
        rig.controller.replay(for: id)
        #expect(rig.controller.activeKey == nil)
    }

    @Test func resettingAnEndpointKeepsTheTranscriptAudioLoss() throws {
        let rig = IdleRig(), reply = idleReply()
        rig.controller.ingest(firstAudioText(reply))
        let id = try #require(rig.controller.latest?.id)
        rig.advance(by: .seconds(20))
        rig.controller.resetPlayback(for: "main")
        #expect(rig.controller.audioProblem(replyID: id) == ReplyPlaybackController.audioDidNotArrive)
    }

    @Test func fallbackResumeRequiresAudioWhenThereIsNoVisibleOwner() {
        let rig = PausedReplyRig(), playback = rig.controller
        var text = idleReply()
        text.audioStreamID = nil
        playback.ingest(firstAudioText(text))
        playback.togglePause()
        #expect(playback.livePlaybackOwnerID == nil)
        rig.ingest(idleReply(), final: false, byte: 1)
        #expect(playback.controlsOwner(in: []) == nil)
        #expect(playback.livePlaybackOwnerID != nil)
        playback.togglePause()
        #expect(playback.livePlaybackOwnerID != nil && !playback.isPaused)
    }

    @Test func anotherThreadsAudioDoesNotBorrowThisRowsControls() throws {
        let rig = PausedReplyRig(), log = ConversationLog(), first = idleReply()
        log.noteReply(firstAudioText(first))
        let entries = log.entries(endpointID: "main", targetID: first.targetID)
        #expect(!entries.isEmpty)
        var other = idleReply()
        other.targetID = "tmux:elsewhere"
        rig.ingest(other, byte: 2)
        #expect(rig.controller.controlsOwner(in: entries) == nil)
        #expect(rig.controller.livePlaybackOwnerID != nil)
    }

    @Test func historicalReplayPassesADeferredUpdate() throws {
        let rig = ProactivePlaybackRig()
        rig.ingest(rig.audio(proactive: false))
        let id = try #require(rig.controller.latest?.id)
        rig.player.completeReply()
        rig.ingest(rig.audio())
        #expect(rig.controller.canReplay(for: id))
        rig.controller.replay(for: id)
        #expect(rig.controller.activeKey?.presentationID == id)
        rig.player.completeReply()
        #expect(rig.controller.queue.count == 1)
    }

    @Test(arguments: [375, 390, 768], [DynamicTypeSize.large, .accessibility3])
    func replyFooterFollowsThePlayer(width: Int, size: DynamicTypeSize) async throws {
        let rig = PausedReplyRig(), first = idleReply(), second = idleReply()
        let log = ConversationLog()
        log.noteReply(firstAudioText(first))
        let entry = try #require(log.entries(endpointID: "main", targetID: first.targetID).first)
        rig.ingest(first, byte: 1)
        try await rig.player.playNext()
        rig.ingest(second, byte: 2)
        try await rig.player.playNext()

        let window = TestHostWindow(size: NSSize(width: width, height: 800))
        defer { window.close() }
        let row = TranscriptEntryView(entry: entry, turn: TranscriptTurn(entry: entry, sessionName: "Session"),
                                      segments: [], audioProblem: nil, copy: { _ in }, present: { _ in })
            .environment(rig.controller)
            .environment(\.stationTheme, .astra)
            .environment(\.dynamicTypeSize, size)
            .environment(\.accessibilityEnabled, true)
            .padding(.horizontal, 20)
        let host = NSHostingView(rootView: row)
        window.mount(host)
        await render(host)
        #expect(label("replay", in: host).contains("Replay"))
        #expect(label("pause", in: host).isEmpty && label("mute", in: host).isEmpty)
        rig.controller.replay(for: entry.id)
        await render(host)
        expectAllActions(in: host)
        rig.controller.toggleMute()
        rig.controller.togglePause()
        await render(host)
        #expect(label("mute", in: host).contains("Unmute"))
        #expect(label("pause", in: host).contains("Resume"))
        #expect(host.frame.width <= CGFloat(width))
    }

    private func expectAllActions(in host: NSView) {
        for (id, text) in [("pause", "Pause"), ("replay", "Replay"), ("mute", "Mute"),
                           ("copy", "Copy"), ("details", "Delivery details")] {
            let actual = label(id, in: host)
            #expect(actual.contains(text))
        }
    }

    private func label(_ id: String, in host: NSView) -> String {
        var search = AudioSettingsAccessibilityTraversal()
        guard let item = search.find("station.transcript.\(id)", in: host) else { return "" }
        var reader = AudioSettingsAccessibilityTraversal()
        return reader.read(item).joined(separator: " ")
    }

    private func render(_ host: NSView) async {
        for _ in 0..<4 {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}
extension ReplyPlaybackRecoveryTests {
    @Test func rebuiltSegmentStreamFailureIsNotANewAudioLoss() throws {
        let rig = IdleRig(), reply = idleReply(), playback = rig.controller
        playback.ingest(segmentAudio(reply, sequence: 0))
        playback.ingest(idleAudio(reply, sequence: 1, final: true, byte: 2))
        let key = try #require(playback.activeKey)
        rig.player.completeReply()
        rig.advance(by: .seconds(1.5))
        rig.player.completeReply()
        playback.replay(for: key.presentationID)
        #expect(playback.streams[key] != nil)
        playback.failPlayback(for: key)
        #expect(playback.replayFailed(for: key.presentationID))
        #expect(playback.audioProblem(replyID: key.presentationID) == nil)
    }
}
#endif
