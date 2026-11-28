import Foundation
import HailProtocol
import Testing
@testable import HailDaemonKit

/// #327 PR 2b-ii: ambient listening follows whichever allowed, live session is selected, with no hard-coded target.
/// Synthetic sessions only, with no capture, installed daemon or physical playback.
@Suite(.frozenGuardBudget) struct AmbientFollowSelectionTests {
    private struct StartedRecord: Equatable {
        let stream: UUID
        let target: String
        let binding: String?
    }

    private func multiTargetHost(
        targets: [AdapterTarget] = [
            AdapterTarget(name: "a", binding: "binding-a"),
            AdapterTarget(name: "b", binding: "binding-b")
        ],
        allowed: [(String, String)] = [("tmux:a", "binding-a"), ("tmux:b", "binding-b")]
    ) async throws -> (HailHost, FakeAdapter) {
        var policy = Policy()
        for (id, binding) in allowed { try policy.allow(id, binding: binding, tier: .open) }
        return try await sessionHost(targets: targets, policy: policy)
    }

    private func openSession(
        _ authorizer: PersonalTerminalAuthorizer, host: HailHost, selecting target: String? = nil,
        capabilities: [String] = []
    ) async throws -> HostSession {
        let session = HostSession(host: host, authorizer: authorizer)
        _ = await session.receive(helloFrame(capabilities: capabilities))
        if let target {
            #expect((await session.receive(sessionFrame(payload: .control(.select(targetID: target))))).frames.isEmpty)
        }
        return session
    }

    private func audioFrame(_ audio: AudioPayload, target: String?) -> Frame {
        sessionFrame(target: target, payload: .audio(audio))
    }

    @Test func followsTwoSelectedSessionsInTurnWithoutRestart() async throws {
        let sink = RecordingAmbientSink(), clock = AmbientTestClock()
        let (host, _) = try await multiTargetHost()
        let gate = AmbientAudioGate(target: nil, sink: sink, sweepInterval: nil, clock: { clock.now })
        let session = try await openSession(PersonalTerminalAuthorizer(ambientAudio: gate), host: host,
                                            selecting: "tmux:a")
        let first = UUID(), second = UUID()
        #expect((await session.receive(audioFrame(ambientSegment(stream: first, sequence: 0), target: "tmux:a")))
            .frames.isEmpty)
        #expect((await session.receive(
            audioFrame(ambientSegment(stream: first, sequence: 1, isFinal: true), target: "tmux:a")
        )).frames.isEmpty)
        #expect((await session.receive(sessionFrame(payload: .control(.select(targetID: "tmux:b"))))).frames.isEmpty)
        #expect((await session.receive(audioFrame(ambientSegment(stream: second, sequence: 0), target: "tmux:b")))
            .frames.isEmpty)
        #expect((await session.receive(
            audioFrame(ambientSegment(stream: second, sequence: 1, isFinal: true), target: "tmux:b")
        )).frames.isEmpty)
        let started = sink.events.compactMap { event -> StartedRecord? in
            guard case .started(let id, _, let scope) = event else { return nil }
            return StartedRecord(stream: id, target: scope.target, binding: scope.binding)
        }
        #expect(started == [
            StartedRecord(stream: first, target: "tmux:a", binding: "binding-a"),
            StartedRecord(stream: second, target: "tmux:b", binding: "binding-b")
        ])
    }

    @Test(arguments: RefusalCase.all)
    func refusesInvalidOrUnauthorizedSelectedTargets(_ scenario: RefusalCase) async throws {
        let sink = RecordingAmbientSink(), clock = AmbientTestClock()
        let (host, adapter) = try await multiTargetHost(targets: scenario.initialTargets,
                                                        allowed: scenario.initialAllowed)
        let gate = AmbientAudioGate(target: nil, sink: sink, sweepInterval: nil, clock: { clock.now })
        let session = try await openSession(PersonalTerminalAuthorizer(ambientAudio: gate), host: host,
                                            selecting: scenario.selected)
        if let mutated = scenario.mutateTargets { await adapter.setTargets(mutated) }
        if let denied = scenario.denyTarget { _ = try await host.deny(denied) }
        let result = await session.receive(
            audioFrame(ambientSegment(stream: UUID(), sequence: 0), target: scenario.frameTarget)
        )
        guard case .error(let code, let message, _) = try onlyControl(result) else {
            Issue.record("expected refusal for \(scenario.name)")
            return
        }
        let active = await gate.activeStream
        #expect(code == .notAllowed && message.hasPrefix("ambient "))
        #expect(sink.events.isEmpty && active == nil)
    }

    @Test func selectionChangeMidStreamEndsActiveStreamAndRefusesContinuation() async throws {
        let sink = RecordingAmbientSink(), clock = AmbientTestClock()
        let (host, _) = try await multiTargetHost()
        let gate = AmbientAudioGate(target: nil, sink: sink, sweepInterval: nil, clock: { clock.now })
        let session = try await openSession(PersonalTerminalAuthorizer(ambientAudio: gate), host: host,
                                            selecting: "tmux:a")
        let stream = UUID()
        #expect((await session.receive(audioFrame(ambientSegment(stream: stream, sequence: 0), target: "tmux:a")))
            .frames.isEmpty)
        #expect((await session.receive(sessionFrame(payload: .control(.select(targetID: "tmux:b"))))).frames.isEmpty)
        let late = await session.receive(audioFrame(ambientSegment(stream: stream, sequence: 1), target: "tmux:a"))
        let active = await gate.activeStream
        #expect(try onlyControl(late) == .error(code: .notAllowed, message: "ambient target is not selected"))
        #expect(sink.endings == [.notAllowed] && active == nil)
    }

    @Test func crossTargetTakeOverAndFailedStartLeavesOwnerUntouched() async throws {
        let sink = RecordingAmbientSink(), clock = AmbientTestClock()
        let (host, _) = try await multiTargetHost(
            targets: [AdapterTarget(name: "a", binding: "binding-a"),
                      AdapterTarget(name: "b", binding: "binding-b"),
                      AdapterTarget(name: "c", binding: "binding-c")],
            allowed: [("tmux:a", "binding-a"), ("tmux:b", "binding-b"), ("tmux:c", "binding-c")]
        )
        let gate = AmbientAudioGate(target: nil, sink: sink, sweepInterval: nil, clock: { clock.now })
        let auth = PersonalTerminalAuthorizer(ambientAudio: gate)
        let caps = [AmbientTakeOver.capability]
        let first = try await openSession(auth, host: host, selecting: "tmux:a", capabilities: caps)
        let denied = try await openSession(auth, host: host, selecting: "tmux:c", capabilities: caps)
        let second = try await openSession(auth, host: host, selecting: "tmux:b", capabilities: caps)
        _ = try await host.deny("tmux:c")
        let streamA = UUID(), streamB = UUID()
        #expect((await first.receive(audioFrame(ambientSegment(stream: streamA, sequence: 0), target: "tmux:a")))
            .frames.isEmpty)
        let deniedResult = await denied.receive(
            audioFrame(ambientSegment(stream: UUID(), sequence: 0), target: "tmux:c")
        )
        #expect(try onlyControl(deniedResult) == .error(
            code: .notAllowed, message: "ambient target is not allowed — run haild targets allow on the Mac"
        ))
        #expect(await gate.activeStream == streamA)
        let takeOver = await second.receive(audioFrame(ambientSegment(stream: streamB, sequence: 0), target: "tmux:b"))
        let activeAfterTakeOver = await gate.activeStream
        #expect(try onlyControl(takeOver) == .ambientMovedHere(from: nil))
        #expect(sink.endings == [.superseded] && activeAfterTakeOver == streamB)
        let moved = await first.receive(audioFrame(ambientSegment(stream: streamA, sequence: 1), target: "tmux:a"))
        #expect(try onlyControl(moved) == .error(code: .notAllowed, message: "ambient moved to another device"))
    }
}

extension AmbientFollowSelectionTests {
    struct RefusalCase: Sendable {
        let name: String
        let mutateTargets: [AdapterTarget]?
        let denyTarget: String?
        let initialTargets: [AdapterTarget]
        let initialAllowed: [(String, String)]
        let selected: String?
        let frameTarget: String?

        static let defaults = [AdapterTarget(name: "a", binding: "binding-a"),
                               AdapterTarget(name: "b", binding: "binding-b")]
        static let bothAllowed = [("tmux:a", "binding-a"), ("tmux:b", "binding-b")]
        static let all: [Self] = [
            .init(name: "denied", mutateTargets: nil, denyTarget: "tmux:b", initialTargets: defaults,
                  initialAllowed: bothAllowed, selected: "tmux:b", frameTarget: "tmux:b"),
            .init(name: "unknown", mutateTargets: [], denyTarget: nil, initialTargets: defaults,
                  initialAllowed: bothAllowed, selected: "tmux:b", frameTarget: "tmux:b"),
            .init(name: "offline", mutateTargets: [AdapterTarget(name: "b", alive: false, binding: "binding-b")],
                  denyTarget: nil, initialTargets: defaults, initialAllowed: bothAllowed,
                  selected: "tmux:b", frameTarget: "tmux:b"),
            .init(name: "unbound", mutateTargets: [AdapterTarget(name: "b", binding: nil)], denyTarget: nil,
                  initialTargets: defaults, initialAllowed: bothAllowed, selected: "tmux:b", frameTarget: "tmux:b"),
            .init(name: "rebound", mutateTargets: [AdapterTarget(name: "b", binding: "different-binding")],
                  denyTarget: nil, initialTargets: defaults, initialAllowed: bothAllowed,
                  selected: "tmux:b", frameTarget: "tmux:b"),
            .init(name: "unselected", mutateTargets: nil, denyTarget: nil, initialTargets: defaults,
                  initialAllowed: bothAllowed, selected: nil, frameTarget: "tmux:a"),
            .init(name: "mismatch", mutateTargets: nil, denyTarget: nil, initialTargets: defaults,
                  initialAllowed: bothAllowed, selected: "tmux:a", frameTarget: "tmux:b"),
            .init(name: "unsafe", mutateTargets: nil, denyTarget: nil,
                  initialTargets: [AdapterTarget(name: "bad; rm", binding: "binding-u")],
                  initialAllowed: [("tmux:bad; rm", "binding-u")], selected: "tmux:bad; rm",
                  frameTarget: "tmux:bad; rm")
        ]
    }
}
