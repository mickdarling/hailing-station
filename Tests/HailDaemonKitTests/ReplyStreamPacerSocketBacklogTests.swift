import Foundation
import HailProtocol
import Testing
@testable import HailDaemonKit

/// #904: loopback LocalReplyEndpoint -> WebSocketListener -> paced synthetic reader, no device/provider/speech.
@Suite(.serialized) struct ReplyStreamPacerSocketBacklogTests {
    @Test(.timeLimit(.minutes(2))) func fortyFiveSecondReplyHasASmallUnreadSocketBacklog() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("hp-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let rig = try await RecipientTestRig.make()
        let listener = try fallbackListener(rig: rig, enabled: false)
        let port = try await listener.start()
        let endpoint = try LocalReplyEndpoint(socketURL: scratch.appendingPathComponent("config/reply.sock"),
            destination: listener, audit: AuditLog(directory: scratch.appendingPathComponent("audit")))
        do {
            try await endpoint.start()
            let clients = try await FallbackSocketPair.connect(port: port, selecting: [RecipientTestRig.target])
            defer { clients.close() }
            let context = try await clients.submitInput(on: 0, rig: rig)
            let descriptor = recipientDescriptor(context, audio: true)
            let response = try await submit(
                FrameCoding.encode(recipientText(descriptor)), socket: endpoint.socketURL.path
            )
            try #require(response.delivered == 1)
            _ = try await recipientSocketReceive(on: clients.sockets[0])
            try await measure(descriptor, socket: endpoint.socketURL.path, terminal: clients.sockets[0])
            await endpoint.stop()
            await listener.stop()
        } catch {
            await endpoint.stop()
            await listener.stop()
            throw error
        }
    }

    private func measure(
        _ descriptor: ReplyDescriptor, socket: String, terminal: URLSessionWebSocketTask
    ) async throws {
        var backlog = SocketReplyBacklog()
        var pacer = ReplyStreamPacer()
        let start = ContinuousClock.now
        var sendAt = start
        var rendered = 0.0
        for sequence in 0..<37 {
            let frame = socketBacklogFrame(descriptor, sequence: sequence)
            guard case .audio(let audio) = frame.payload else { throw TestSupportError.expectedOneControl }
            let seconds = ReplyStreamPacer.seconds(pcm16Bytes: audio.bytes.count, sampleRate: 24_000)
            rendered += seconds
            let readyAt = start + .seconds(rendered / 2.5)
            sendAt = try pacer.admit(audio: seconds, at: max(readyAt, sendAt))
            // Run the renderer and playout on the same fixture timeline. Each step still requires real socket I/O.
            // Charge a send before a read at the same instant, so a frame crossing that boundary counts as unread.
            while backlog.result.read < sequence, let readAt = backlog.nextReadAt, readAt < sendAt {
                try await backlog.read(on: terminal)
            }
            let encoded = try FrameCoding.encode(frame)
            let response = try await submit(encoded, socket: socket)
            try #require(response.delivered == 1)
            backlog.sent(sequence, pcm: audio.bytes.count, json: encoded.count, seconds: seconds, at: sendAt)
        }
        while backlog.result.read < 37 { try await backlog.read(on: terminal) }
        let result = backlog.result
        print("#904 socket: frames=\(result.frames) pcmBytes=\(result.pcm) jsonBytes=\(result.json) "
              + "leadSeconds=\(result.lead)")
        #expect(result.frames <= 5)
        #expect(result.pcm <= 300_000)
        // Preserve the original lead budget including the full frame and 1 s of observation slack.
        #expect(result.lead <= ReplyStreamPacer.leadSeconds + 1.25 + 1)
        #expect(result.read == 37)
    }
}

/// Same 24 kHz mono PCM ramp as StreamedReplyFrames; the deterministic CLI-target test uses that actual helper.
private func socketBacklogFrame(_ descriptor: ReplyDescriptor, sequence: Int) -> Frame {
    let size = sequence == 0 ? 24_000 : (sequence == 1 ? 36_000 : 60_000)
    return Frame(timestamp: 1, target: descriptor.targetID, source: descriptor.hostID,
        payload: .audio(AudioPayload(codec: .pcm16, sampleRate: 24_000, channels: 1, sequence: sequence,
            streamID: descriptor.audioStreamID, isFinal: false, bytes: Data(count: size), reply: descriptor)))
}

/// Counts acknowledged host sends not yet read by the application. URLSession/kernel prefetch is not observable.
private struct SocketReplyBacklog {
    struct Result {
        var frames = 0, pcm = 0, json = 0, read = 0
        var lead = 0.0
    }
    private var unread: [Int: (pcm: Int, json: Int)] = [:]
    private var firstSendAt: ContinuousClock.Instant?
    private var audio = 0.0
    private(set) var nextReadAt: ContinuousClock.Instant?
    private(set) var result = Result()

    mutating func sent(_ sequence: Int, pcm: Int, json: Int, seconds: Double, at sendAt: ContinuousClock.Instant) {
        let first = firstSendAt ?? sendAt
        firstSendAt = first
        nextReadAt = nextReadAt ?? first
        audio += seconds
        unread[sequence] = (pcm, json)
        result.frames = max(result.frames, unread.count)
        result.pcm = max(result.pcm, unread.values.reduce(0) { $0 + $1.pcm })
        result.json = max(result.json, unread.values.reduce(0) { $0 + $1.json })
        let elapsed = first.duration(to: sendAt).components
        result.lead = max(result.lead, audio - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18)
    }

    mutating func read(on terminal: URLSessionWebSocketTask) async throws {
        let frame = try await recipientSocketReceive(on: terminal, step: "synthetic paced reader", within: .seconds(45))
        guard case .audio(let audio) = frame.payload else { throw TestSupportError.expectedOneControl }
        try #require(audio.sequence == result.read)
        unread[audio.sequence] = nil
        result.read += 1
        let readAt = try #require(nextReadAt)
        nextReadAt = readAt + .seconds(ReplyStreamPacer.seconds(pcm16Bytes: audio.bytes.count, sampleRate: 24_000))
    }
}
