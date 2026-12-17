import Foundation
import HailProtocol
import Testing
@testable import HailDaemonKit

@Suite struct AmbientContinuityTests {
    let clock = AmbientTestClock()
    let sink = RecordingAmbientSink()
    let holder = UUID()
    let stream = UUID()

    @Test func gapThenIdleOnlyOffersTheOwnerAFreshStart() async {
        let gate = ambientGate(sink: sink, clock: clock)
        #expect(await gate.admit(ambientSegment(stream: stream, sequence: 0), connection: holder) == nil)
        for sequence in [15, 45] {
            clock.advance(.seconds(3))
            #expect(await gate.admit(ambientSegment(stream: stream, sequence: sequence), connection: holder) == nil)
        }
        #expect(sink.segments == [0, 15, 45] && sink.endings.isEmpty)
        clock.advance(AmbientAudioGate.idleTimeout)
        await gate.expireIdle()
        let late = ambientSegment(stream: stream, sequence: 46)
        #expect(await gate.admission(late, frameTarget: "tmux:a", selectedTarget: "tmux:a",
                                     connection: holder, device: "phone") ==
            .refused(.notAllowed, "ambient stopped: stream idle"))
        #expect(await gate.admit(late, connection: UUID()) == .malformed)
        #expect(await gate.admit(ambientSegment(stream: stream, sequence: 0), connection: holder) == .malformed)
        var fresh = ambientSegment(stream: UUID(), sequence: 0)
        fresh.isResume = true
        #expect(await gate.admit(fresh, connection: holder) == nil)
        #expect(await gate.activeStream == fresh.streamID)
        #expect(sink.endings == [.idle] && sink.segments == [0, 15, 45, 0])
    }

    @Test(arguments: [false, true])
    func aRetiredPeersDelayedStartCannotEvictASpeaker(resume: Bool) async throws {
        let gate = ambientGate(sink: sink, clock: clock)
        #expect(await gate.admit(ambientSegment(stream: stream, sequence: 0), connection: holder) == nil)
        let late = UUID()
        var audio = ambientSegment(stream: UUID(), sequence: 0)
        audio.isResume = resume
        let transport = ReplyTransportLifecycle()
        let permit = try #require(transport.issuePermit())
        transport.retire()
        let refusal = await HostSession.$deliveryPeer.withValue(permit) {
            await gate.admit(audio, connection: late)
        }
        #expect(refusal != nil)
        await gate.end(connection: late)
        #expect(await gate.admit(audio, connection: late) != nil)
        #expect(await gate.activeStream == stream)
        #expect(sink.endings.isEmpty && sink.segments == [0])
    }

    private func peer(_ host: HailHost, gate: AmbientAudioGate, install: UUID) async throws -> HostSession {
        let session = HostSession(host: host, authorizer: PersonalTerminalAuthorizer(ambientAudio: gate))
        let hello = HelloInfo(versions: [1], capabilities: [], deviceName: "synthetic",
                              deviceKind: "phone", deviceID: install)
        _ = try onlyControl(await session.receive(sessionFrame(payload: .control(.hello(hello)))))
        let select = sessionFrame(payload: .control(.select(targetID: "tmux:a")))
        #expect(await session.receive(select).frames.isEmpty)
        return session
    }

    @Test func overlappingConnectionsYieldUntilTheHolderIsGone() async throws {
        var policy = Policy()
        try policy.allow("tmux:a", binding: "binding-a", tier: .open)
        let (host, _) = try await sessionHost(targets: [AdapterTarget(name: "a", binding: "binding-a")], policy: policy)
        let gate = ambientGate(sink: sink, clock: clock)
        let install = UUID()
        let first = try await peer(host, gate: gate, install: install)
        let start = sessionFrame(target: "tmux:a", payload: .audio(ambientSegment(stream: stream, sequence: 0)))
        #expect(await first.receive(start).frames.isEmpty)
        let next = try await peer(host, gate: gate, install: install)
        let other = try await peer(host, gate: gate, install: UUID())
        var audio = ambientSegment(stream: UUID(), sequence: 0)
        audio.isResume = true
        let resume = sessionFrame(target: "tmux:a", payload: .audio(audio))
        for (peer, reason) in [(next, "ambient stopped: reconnect overlap"), (other, "ambient moved to phone")] {
            let response = await peer.receive(resume)
            #expect(try onlyControl(response) == .error(code: .notAllowed, message: reason))
            #expect(await gate.activeStream == stream)
        }
        let more = sessionFrame(target: "tmux:a", payload: .audio(ambientSegment(stream: stream, sequence: 1)))
        #expect(await first.receive(more).frames.isEmpty)
        #expect(sink.endings.isEmpty && sink.segments == [0, 1])
        await gate.end(connection: first.connectionID)
        #expect(await next.receive(resume).frames.isEmpty)
        #expect(await gate.activeStream == audio.streamID)
        #expect(sink.endings == [.peerEnded])
    }
}

extension AmbientContinuityTests {
    @Test func childFailureAllowsResumeAndContinuationOnTheSameConnection() async {
        let gate = ambientGate(sink: sink, clock: clock)
        #expect(await gate.admit(ambientSegment(stream: stream, sequence: 0), connection: holder) == nil)
        #expect(await gate.endForFailure(stream: stream, connection: holder, latest: { _, _ in false }))
        #expect(await gate.activeStream == nil)
        #expect(await gate.admit(ambientSegment(stream: stream, sequence: 0), connection: holder) == .malformed)

        let resumed = UUID()
        for sequence in 0...2 {
            var audio = ambientSegment(stream: resumed, sequence: sequence, isFinal: sequence == 2)
            audio.isResume = sequence == 0
            #expect(await gate.admit(audio, connection: holder) == nil)
        }
        #expect(sink.segments == [0, 0, 1, 2])
        #expect(sink.endings == [.childFailed, .final])
        #expect(await gate.activeStream == nil)
    }

    @Test func afterChildFailureOnlyExplicitListenHereCanTakeOver() async {
        let gate = ambientGate(sink: sink, clock: clock)
        #expect(await gate.admit(ambientSegment(stream: stream, sequence: 0), connection: holder) == nil)
        #expect(await gate.endForFailure(stream: stream, connection: holder, latest: { _, _ in false }))
        let other = ambientSegment(stream: UUID(), sequence: 0)
        #expect(await gate.admission(other, frameTarget: "tmux:a", selectedTarget: "tmux:a",
                                     connection: UUID(), device: "pad") == .admitted)
        var start = ambientSegment(stream: UUID(), sequence: 0)
        start.isResume = true
        #expect(await gate.admission(start, frameTarget: "tmux:a", selectedTarget: "tmux:a",
                                     connection: holder, device: "phone") ==
            .refused(.notAllowed, "ambient moved to pad"))
        #expect(await gate.activeStream == other.streamID)
        start.isResume = false
        #expect(await gate.admission(start, frameTarget: "tmux:a", selectedTarget: "tmux:a",
                                     connection: holder, device: "phone") == .tookOver(from: "pad"))
        #expect(await gate.activeStream == start.streamID)
        #expect(sink.segments == [0, 0, 0])
        #expect(sink.endings == [.childFailed, .superseded])
    }

    @Test func childFailureCannotEndAnotherOwnersOrANewerStream() async {
        let gate = ambientGate(sink: sink, clock: clock)
        #expect(await gate.admit(ambientSegment(stream: stream, sequence: 0), connection: holder) == nil)
        #expect(await !gate.endForFailure(stream: stream, connection: UUID(), latest: { _, _ in true }))
        #expect(await gate.activeStream == stream)
        let next = UUID()
        #expect(await gate.admit(ambientSegment(stream: next, sequence: 0), connection: holder) == nil)
        #expect(await !gate.endForFailure(stream: stream, connection: holder, latest: { _, _ in false }))
        #expect(await gate.activeStream == next)
        #expect(sink.endings == [.superseded])
    }

    @Test func aResumeFromAnotherSelectionOnTheSameSocketCannotReplaceTheSpeaker() async {
        let gate = AmbientAudioGate(sink: sink, sweepInterval: nil, clock: { clock.now })
        let original = AmbientSelection(target: "tmux:a", generation: UUID())
        let start = ambientSegment(stream: stream, sequence: 0)
        #expect(await gate.admission(start, frameTarget: original.target, selection: original,
                                     connection: holder, device: "phone") == .admitted)
        for target in ["tmux:a", "tmux:b"] {
            let replacement = AmbientSelection(target: target, generation: UUID())
            var retry = ambientSegment(stream: UUID(), sequence: 0)
            retry.isResume = true
            #expect(await gate.admission(retry, frameTarget: target, selection: replacement,
                                         connection: holder, device: "phone") ==
                .refused(.notAllowed, "ambient moved to phone"))
        }
        #expect(await gate.activeStream == stream)
        #expect(sink.endings.isEmpty && sink.segments == [0])
    }
}
