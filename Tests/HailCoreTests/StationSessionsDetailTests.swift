import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
struct StationSessionsDetailTests {
    @Test func previewUsesOnlyMessagesForThisHostAndTarget() throws {
        let target = TargetInfo(id: "workbench", kind: "tmux", name: "Workbench", alive: true)
        let option = Destination(endpoint: try endpoint("studio"), target: target)
        let log = ConversationLog()
        log.noteSent("Other host", endpointID: "annex", targetID: target.id)
        log.noteSent("Other session", endpointID: option.hostID, targetID: "other")
        log.noteOverheard("Unsent remark", owner: true, endpointID: option.hostID, targetID: target.id)
        #expect(option.latestMessage(in: log) == nil)

        log.noteSent("First", endpointID: option.hostID, targetID: target.id)
        let latestID = log.noteSent("Latest", endpointID: option.hostID, targetID: target.id)
        log.noteOverheard("Later remark", owner: false, endpointID: option.hostID, targetID: target.id)
        let latest = option.latestMessage(in: log)
        let message = try #require(latest)
        #expect(message.id == latestID && message.text == "Latest")
    }

    @Test func reopeningConfirmedSessionPreservesBindingCaptureAndPlayingReply() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        let root = try RootView(rig: rig, selectionStore: RootSelectionStore())
        let audio = IdleRig()
        root.playback = audio.controller
        let reply = idleReply()
        root.playback.ingest(idleAudio(reply, sequence: 0, final: true, byte: 1))
        let before = try rig.currentBinding()
        let option = try #require(root.destination)
        let sent = try await rig.socket.sentFrames().count
        let result = await root.openSession(option)
        #expect(result == .opened)
        #expect(try await rig.socket.sentFrames().count == sent)
        #expect(try rig.currentBinding() == before)
        #expect(rig.controller.isListening && rig.released == 0)
        #expect(root.playback.isReplyAudioOutputBusy && audio.player.cancelCount == 0)
        audio.player.completeReply()
        #expect(audio.status(of: reply) == "Played")
        await rig.close()
    }

    @Test func changingSessionWarnsBeforeSelectingAndRoutesFreshAmbientToTheNewTarget() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        let root = try RootView(rig: rig, selectionStore: RootSelectionStore())
        let option = try await addAnotherSession(in: rig, root: root)
        let audio = IdleRig()
        root.playback = audio.controller
        let reply = idleReply()
        root.playback.ingest(idleAudio(reply, sequence: 0, final: true, byte: 1))
        let original = try #require(root.destination)
        let before = try rig.currentBinding()
        let sent = try await rig.socket.sentFrames().count
        #expect(await root.openSession(option) == .needsConfirmation(.ambient))
        #expect(root.destination == original)
        #expect(rig.controller.isListening && rig.controller.binding == before)
        #expect(try rig.currentBinding() == before)
        #expect(try await rig.socket.sentFrames().count == sent)
        #expect(audio.controller.isReplyAudioOutputBusy && audio.player.cancelCount == 0)

        let selection = Task { await root.openSession(option, confirmedWarning: .ambient) }
        try await confirmSelection(in: rig, after: sent)
        #expect(await selection.value == .opened)
        #expect(root.destination == option)
        await root.reconcileAmbientDestination()
        #expect(!rig.controller.isOn)
        let binding = try #require(root.ambientDestinationBinding)
        #expect(binding.hostID == option.hostID && binding.targetID == option.target.id)
        await rig.controller.turnOn(for: binding)
        #expect(root.confirmedListeningActivity == .streaming)
        try await rig.feed()
        let targetID = option.target.id
        try await waitUntil {
            try await rig.socket.sentFrames().dropFirst(sent).contains { frame in
                guard case .audio = frame.payload else { return false }
                return frame.target == targetID
            }
        }
        await rig.close()
    }

    @Test func bufferedReplyAudioPlaysOutAfterSameHostSwitchWithAmbientAndTalkOff() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start(listening: false)
        let root = try RootView(rig: rig, selectionStore: RootSelectionStore())
        let option = try await addAnotherSession(in: rig, root: root)
        let audio = IdleRig()
        root.playback = audio.controller
        let reply = ReplyDescriptor(id: UUID(), hostID: rig.endpoint.id, targetID: rig.target.id, audioStreamID: UUID())
        // The final frame is already buffered before switching. Later host delivery is outside this fixture.
        let event = idleAudio(reply, sequence: 0, final: true, byte: 1, endpoint: rig.endpoint.id)
        root.playback.ingest(event)
        #expect(audio.controller.isReplyAudioOutputBusy)
        let sent = try await rig.socket.sentFrames().count

        let selection = Task { await root.openSession(option, manualTalkActive: false) }
        try await confirmSelection(in: rig, after: sent)
        #expect(await selection.value == .opened)
        #expect(root.destination == option)
        await root.reconcileAmbientDestination()
        #expect(!rig.controller.isOn)
        #expect(audio.controller.isReplyAudioOutputBusy && audio.player.cancelCount == 0)
        audio.player.completeReply()
        #expect(audio.status(of: reply) == "Played")
        await rig.close()
    }

    @Test func listeningActivityBelongsOnlyToTheBoundDestination() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        let root = try RootView(rig: rig, selectionStore: RootSelectionStore())
        #expect(root.confirmedListeningActivity == .streaming)
        root.selectedHostID = "annex"
        #expect(root.confirmedListeningActivity == nil)
        root.selectedHostID = rig.endpoint.id
        root.selectedTargetID = "other"
        #expect(root.confirmedListeningActivity == nil)
        await rig.close()
    }

    private func addAnotherSession(in rig: AmbientReconnectRig, root: RootView) async throws -> Destination {
        let next = TargetInfo(id: "other", kind: "tmux", name: "Other", alive: true)
        try await rig.socket.push(.targets([rig.target, next]))
        try await waitUntil { await MainActor.run { root.availableDestinations.count == 2 } }
        return try #require(root.availableDestinations.first { $0.target.id == next.id })
    }

    private func confirmSelection(in rig: AmbientReconnectRig, after count: Int) async throws {
        try await waitUntil { try await rig.selectionPing(after: count) != nil }
        let nonce = try #require(try await rig.selectionPing(after: count))
        try await rig.socket.push(.pong(nonce: nonce))
    }
}
