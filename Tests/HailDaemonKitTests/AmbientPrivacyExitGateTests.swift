#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailDaemonKit

/// #1644. One synthetic public sample, then two exit-only samples separated by simulated time.
/// The fake child can emit exit only after it has read all three. No network listener is started.
@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget)
struct AmbientPrivacyExitGateTests {
    private let target = RecipientTestRig.target
    private let stream = UUID()
    private let clock = AmbientTestClock()

    @Test func markedAudioCannotOpenOrFinishAStreamOrReachAnOrdinarySink() async throws {
        let sink = RecordingAmbientSink(), connection = UUID()
        let gate = ambientGate(sink: sink, clock: clock)
        #expect(!gate.supportsPrivacyExitAudio)
        var chunk = ambientSegment(stream: stream, sequence: 0)
        try #require(await gate.admit(chunk, connection: connection) == nil)
        chunk.privacyExitOnly = true
        let opening = try FrameCoding.encode(sessionFrame(payload: .audio(chunk)))
        #expect(throws: (any Error).self) { try FrameCoding.decode(opening) }
        chunk.sequence = 1
        try #require(await gate.admit(chunk, connection: connection) == nil)
        #expect(sink.segments == [0])
        chunk.isFinal = true
        let final = try FrameCoding.encode(sessionFrame(payload: .audio(chunk)))
        #expect(throws: (any Error).self) { try FrameCoding.decode(final) }
    }

    @Test func localExitKeepsTheSameChildBeyondIdleAndDropsLatePrivateAudio() async throws {
        let fake = try FakeRightyo(Self.script)
        defer { fake.cleanUp() }
        try fake.install(fixture: "enrolled-formed-request.jsonl")
        let rig = try await RecipientTestRig.make()
        let router = AmbientRightyoRouter(configuration: .init(
            executable: fake.executable, config: fake.config, target: target, binding: "reply-binding",
            allowSynthetic: true, replyControl: true
        ))
        let gate = AmbientAudioGate(target: target, sink: router, sweepInterval: nil, clock: { clock.now })
        let auth = PersonalTerminalAuthorizer(ambientAudio: gate)
        let listener = try WebSocketListener(bindAddress: "127.0.0.1", port: 0, host: rig.host,
                                             authorizer: auth, ambient: router)
        let session = HostSession(host: rig.host, authorizer: auth, hostName: "mac-test")
        do {
            try await openAndEnterPrivacy(session, router: router)
            try await exerciseExit(session, gate: gate, router: router)
            #expect(await rig.adapter.contexts.isEmpty)
        } catch {
            await listener.stop()
            throw error
        }
        await listener.stop()
    }

    private func openAndEnterPrivacy(_ session: HostSession, router: AmbientRightyoRouter) async throws {
        let hello = HelloInfo(versions: [1], capabilities: [DuckMode.capability], deviceName: "test", deviceKind: "mac")
        let answer = try onlyControl(await session.receive(sessionFrame(payload: .control(.hello(hello)))))
        guard case .hello(let info) = answer else { throw TestSupportError.expectedOneControl }
        #expect(info.capabilities.contains(AudioPayload.privacyExitCapability))
        _ = await session.receive(sessionFrame(payload: .control(.select(targetID: target))))
        try await send(0, on: session)
        try await wait { router.activePipeline?.childStarted == true }
        _ = await session.receive(sessionFrame(payload: .control(.setPrivacy(on: true))))
        let connection = await session.connectionID
        try #require(router.duckMode(connection: connection))
        try await wait { router.activePipeline?.hearsAudio == true }
    }

    private func exerciseExit(_ session: HostSession, gate: AmbientAudioGate,
                              router: AmbientRightyoRouter) async throws {
        let child = try #require(router.activePipeline)
        let connection = await session.connectionID
        clock.advance(.seconds(20))
        try await send(1, on: session)
        clock.advance(.seconds(20))
        await gate.expireIdle()
        #expect(await gate.activeStream == stream)
        #expect(router.activePipeline === child && router.duckMode(connection: connection))
        try await send(2, on: session)
        try await wait { !router.duckMode(connection: connection) }
        try await send(3, on: session) // Captured privately, arrived after Off.
        clock.advance(AmbientAudioGate.idleTimeout)
        await gate.expireIdle()
        await router.settle()
        #expect(await gate.activeStream == nil)
        #expect(child.counters.writtenBytes == 6)
    }

    private func send(_ sequence: Int, on session: HostSession) async throws {
        var chunk = ambientSegment(stream: stream, sequence: sequence, bytes: 2)
        chunk.privacyExitOnly = sequence > 0
        let frame = sessionFrame(target: target, payload: .audio(chunk))
        let decoded = try FrameCoding.decode(FrameCoding.encode(frame))
        try #require(decoded == frame)
        try #require(await session.receive(decoded).frames.isEmpty)
    }

    private func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(ready())
    }

    private static let script = """
    \(FakeRightyo.ackingControl())
    /usr/bin/head -1 events.jsonl | /usr/bin/sed -e "s/formed-demo/$7/g"\(FakeRightyo.duckV3)
    \(FakeRightyo.untilFirstAck)
    /bin/dd bs=1 count=6 of=/dev/null 2>/dev/null
    echo "{\\"schema_version\\":1,\\"type\\":\\"privacy\\",\\"action\\":\\"exit\\",\\"session_id\\":\\"$7\\",\
    \\"sequence\\":1001,\\"emitted_at_ms\\":2000}"
    \(FakeRightyo.ackingTail)
    """
}
#endif
