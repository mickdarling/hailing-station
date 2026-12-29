#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

/// #1646. Exercise the actual socket consumer and the same log and speaker labels as the Mac document.
@MainActor
struct AmbientFinalDisplayTests {
    private let stream = UUID()
    private let target = "tmux:a"

    private func frame(_ position: Int, _ text: String, kind: AmbientFinal.Kind = .request,
                       id: UUID = UUID()) -> Frame {
        let final = AmbientFinal(text: text, stream: stream, position: position, utterance: id, kind: kind)
        return Frame(timestamp: 1, source: "haild", payload: .control(.ambientFinal(targetID: target, final: final)))
    }

    @Test(arguments: [false, true])
    func continuedSpeechDuringStreamingPlayback(overheard: Bool) async throws {
        let ready = try await readyHeardStore()
        let (store, socket, host) = (ready.store, ready.socket, ready.endpoint.id)
        let hello = try await socket.sentFrames().first
        guard case .control(.hello(let info)) = hello?.payload else { Issue.record("missing hello"); return }
        #expect(info.capabilities.contains(AmbientFinal.capability))
        let player = DuplexPlayer()
        let playback = ReplyPlaybackController(player: player)
        store.wireReplyPlayback(playback)
        let reply = ReplyDescriptor(id: UUID(), hostID: "synthetic", targetID: target, audioStreamID: UUID())
        try await socket.push(FrameCoding.encode(frame(1, "Begin")))
        try await sendReply(reply, on: socket, sequence: 0)
        try await waitUntil { await MainActor.run { playback.isReplyAudioOutputBusy } }
        let bridge = UUID()
        if overheard {
            let early = Frame(id: bridge, timestamp: 1, source: "haild", payload: .control(.ambientOverheard(
                targetID: target, text: "Continue", speaker: "other"
            )))
            try await socket.push(FrameCoding.encode(early))
        }
        let followUp = frame(3, "Continue")
        let context = frame(2, "Continue", kind: .otherContext, id: bridge)
        for notice in [followUp, context, context, followUp, frame(4, "Continue")] {
            try await socket.push(FrameCoding.encode(notice))
        }
        try await sendReply(reply, on: socket, sequence: 1)
        try await waitUntil { await MainActor.run { store.replyFrames.count == 4 } }
        let rows = store.conversation.entries(endpointID: host, targetID: target, addressed: true)
        #expect(rows.map(\.text) == ["Begin", "Answer 1", "Continue", "Continue", "Continue"])
        #expect(rows.map(\.ambientPosition) == [1, nil, 2, 3, 4])
        #expect(Set(rows.map(\.id)).count == 5 && rows.allSatisfy { !$0.overheard })
        let turns = rows.map { TranscriptTurn(entry: $0, sessionName: nil) }
        #expect(turns.map(\.speaker) == ["You", "Haili", "Unknown", "You", "You"])
        #expect(turns.map(\.delivery) == [.heard, .reply, .heard, .heard, .heard])
        #expect(playback.isReplyAudioOutputBusy && player.calls.filter { $0.name == "schedule" }.count == 2)
        try await refuse(followUp.id, on: ready)
        #expect(store.conversation.entries.filter(\.notSent).map(\.ambientPosition) == [3])
        await store.disconnect(host)
    }

    private func sendReply(_ reply: ReplyDescriptor, on socket: ScriptedSocket, sequence: Int) async throws {
        let text = TextPayload(text: "Answer \(sequence)", reply: reply)
        let audio = AudioPayload(codec: .pcm16, sampleRate: 24_000, channels: 1, sequence: sequence,
                                 streamID: reply.audioStreamID, isFinal: sequence == 1,
                                 bytes: Data([1, 0]), reply: reply)
        for payload: FramePayload in [.text(text), .audio(audio)] {
            let frame = Frame(timestamp: 1, target: target, source: reply.hostID, payload: payload)
            try await socket.push(FrameCoding.encode(frame))
        }
    }

    @Test func privateNoticesDoNotEnterHistoryOrReappearAfterExit() async throws {
        let ready = try await readyHeardStore()
        let (store, socket, host) = (ready.store, ready.socket, ready.endpoint.id)
        try await socket.push(.duckMode(on: true, reason: "device"))
        try await socket.push(FrameCoding.encode(frame(2, "Hidden request")))
        try await socket.push(FrameCoding.encode(frame(1, "Hidden context", kind: .ownerContext)))
        try await socket.push(.duckMode(on: false, reason: "device"))
        try await socket.push(FrameCoding.encode(frame(3, "Public")))
        try await waitUntil { await MainActor.run { store.conversation.entries.last?.text == "Public" } }
        #expect(store.conversation.entries.map(\.text) == ["Public"])
        await store.disconnect(host)
    }
}
#endif
