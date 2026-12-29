#if os(macOS)
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailDaemonKit

/// Synthetic JSONL only. The bridge has no request, no speaker ID and an unknown role.
@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget)
struct AmbientFinalRelayTests {
    private func events(delayBridgeAttention: Bool = false) throws -> Data {
        var lines = Data(), sequence = 0
        func emit(_ type: String, _ fields: [String: Any]) throws {
            sequence += 1
            var event = fields
            event["schema_version"] = 1
            event["session_id"] = "tool-demo"
            event["type"] = type
            event["sequence"] = sequence
            event["emitted_at_ms"] = 3_000
            lines.append(try JSONSerialization.data(withJSONObject: event))
            lines.append(10)
        }
        try emit("session", ["phase": "started", "conversation": ["version": 1], "capabilities": [
            "activation": "finalized-turn", "partials": false, "speakers": "enrolled", "context": true
        ]])
        var context: [[String: Any]] = [], delayed: [String: Any]?
        for index in 0..<5 {
            let start = 500 * index, key = "part-\(index)", bridge = index == 2
            var turn = RightyoInputConsumerTests().turn(key, start: start, end: start + 430)
            turn["text"] = bridge ? "Bridge" : "Continue"
            turn["role"] = bridge ? "unknown" : "owner"
            if bridge { turn.removeValue(forKey: "speaker_id") }
            try emit("transcript", ["turn": turn])
            let decision: [String: Any] = [
                "label": bridge ? "uncertain" : "attend", "recipient_kind": index == 0 ? "system" : "unknown",
                "confidence": 0.95, "model": "mock", "provider": "mock", "follow_up": index > 0 && !bridge,
                "role": bridge ? "unknown" : "owner"
            ]
            var attention: [String: Any] = ["decision": decision, "utterance_id": key]
            if !bridge { attention["request_id"] = "tool-demo:\(key)" }
            if bridge && delayBridgeAttention { delayed = attention } else { try emit("attention", attention) }
            if !bridge {
                try emit("request", ["turn": turn, "request_id": "tool-demo:\(key)", "decision": decision,
                                     "context": ["turns": context], "decision_at_ms": 2_900, "acknowledge": false])
            }
            context.append(turn)
        }
        if let delayed { try emit("attention", delayed) }
        try emit("session", ["phase": "stopped"])
        return lines
    }

    @Test func contextEchoBeforeAttentionStaysExcludedAfterTheEchoWindowCloses() async throws {
        let fake = try FakeRightyo(RightyoAmbientPipelineTests.echoFixture)
        defer { fake.cleanUp() }
        try events(delayBridgeAttention: true).write(to: fake.directory.appendingPathComponent("events.jsonl"))
        let checks = Mutex(0)
        var settings = RightyoAmbientPipeline.Configuration(
            executable: fake.executable, config: fake.config, target: "tmux:demo", binding: "pinned",
            connection: UUID(), allowSynthetic: true, timing: .init(eofGrace: 20, termGrace: 20),
            isEcho: { text in
                guard text == "Bridge" else { return false }
                return checks.withLock { $0 += 1; return $0 == 1 }
            }
        )
        settings.heardRequests = AmbientHeardRequests(show: { _, _ in }, finish: { _, _ in }, context: { _ in
            Issue.record("The echo appeared in request context")
        })
        settings.onOverheard = { _, _, _ in Issue.record("Late attention replayed the echo") }
        let pipeline = try RightyoAmbientPipeline(configuration: settings, dispatcher: RecordingAmbientDispatcher())
        pipeline.finishInput()
        #expect(try await pipeline.run().delivered == 4)
        #expect(checks.withLock { $0 } == 1)
    }

    @Test func rapidFollowUpsShowEachDeliveredFinalOnceAcrossOverlappingContext() async throws {
        let fake = try FakeRightyo(RightyoAmbientPipelineTests.echoFixture)
        defer { fake.cleanUp() }
        try events().write(to: fake.directory.appendingPathComponent("events.jsonl"))
        let dispatcher = RecordingAmbientDispatcher()
        let finals = Mutex<[AmbientFinal]>([]), overheard = Mutex<[UUID]>([])
        var settings = RightyoAmbientPipeline.Configuration(
            executable: fake.executable, config: fake.config, target: "tmux:demo", binding: "pinned",
            connection: UUID(), allowSynthetic: true, timing: .init(eofGrace: 20, termGrace: 20)
        )
        settings.heardRequests = AmbientHeardRequests(show: { _, final in
            finals.withLock { $0.append(final) }
        }, finish: { _, _ in }, context: { prior in
            finals.withLock { $0.append(contentsOf: prior) }
        }, overheard: { id, _, _, _ in overheard.withLock { $0.append(id) } })
        let pipeline = try RightyoAmbientPipeline(configuration: settings, dispatcher: dispatcher)
        pipeline.finishInput()
        #expect(try await pipeline.run().delivered == 4)
        let delivered = await dispatcher.requests
        let prompt = try RightyoInputConsumerTests().promptBody(#require(delivered.last?.text))
        let body = try #require(JSONSerialization.jsonObject(with: Data(prompt.utf8)) as? [String: Any])
        let context = try #require(body["context"] as? [String: Any])
        let turns = try #require(context["turns"] as? [[String: Any]])
        let request = try #require(body["request"] as? [String: Any])
        let rows = finals.withLock { $0 }.sorted { $0.position < $1.position }
        #expect(rows.map(\.text) == (turns + [request]).compactMap { $0["text"] as? String })
        #expect(rows.map(\.position) == [1, 2, 3, 4, 5])
        #expect(Set(rows.map(\.stream)).count == 1 && Set(rows.map(\.utterance)).count == 5)
        #expect(rows.map(\.kind) == [.request, .request, .otherContext, .request, .request])
        #expect(rows.filter { $0.kind == .otherContext }.map(\.utterance) == overheard.withLock { $0 })
    }

    @Test(arguments: ["refused", "echo", "dictation", "private"])
    func suppressedContextNeverReachesDisplay(_ scenario: String) async throws {
        let fake = try FakeRightyo(#"""
        /bin/cat > /dev/null
        /usr/bin/sed -e "s/tool-demo/$7/g" \
          -e 's/"phase": "started"/"duck": {"version": 3}, "phase": "started"/' events.jsonl
        """#)
        defer { fake.cleanUp() }
        try fake.install(fixture: "tool-events.jsonl")
        let dispatcher = RecordingAmbientDispatcher(refusal: scenario == "refused" ? .inputPending : nil)
        let shown = Mutex<[AmbientFinal]>([])
        var settings = RightyoAmbientPipeline.Configuration(
            executable: fake.executable, config: fake.config, target: "tmux:demo", binding: "pinned",
            connection: UUID(), allowSynthetic: true, timing: .init(eofGrace: 20, termGrace: 20),
            isEcho: { scenario == "echo" && $0.contains("Friday") }
        )
        settings.heardRequests = AmbientHeardRequests(show: { _, final in
            shown.withLock { $0.append(final) }
        }, finish: { _, _ in }, context: { prior in
            shown.withLock { $0.append(contentsOf: prior) }
        }, overheard: { _, _, _, _ in })
        settings.onVoiceDuck = { _ in }
        settings.replyControl = true
        let pipeline = try RightyoAmbientPipeline(configuration: settings, dispatcher: dispatcher)
        if scenario == "private" { pipeline.reportDuck(true) }
        if scenario == "dictation" {
            #expect(pipeline.send(audio: Data(repeating: 1, count: 3_200), sequence: 0, dictating: true).accepted)
        }
        pipeline.finishInput()
        let result = try await pipeline.run()
        #expect(result.delivered == (["private", "refused"].contains(scenario) ? 0 : 1))
        #expect(shown.withLock { $0 }.map(\.kind) == (scenario == "private" ? [] : [.request]))
    }

    @Test func capableConnectionGetsLongFinalAndOnlyRequestCorrelatesRefusal() async throws {
        let run = try await HeardTurnRig.make(capabilities: HeardTurnRig.capabilities + [AmbientFinal.capability])
        defer { run.pair.close() }
        let request = UUID(), stream = UUID(), target = RecipientTestRig.target
        let final = AmbientFinal(text: String(repeating: "語", count: 3_000), stream: stream, position: 2,
                                 utterance: UUID(), kind: .request)
        let prior = AmbientFinal(text: "Earlier", stream: stream, position: 1, utterance: UUID(), kind: .ownerContext)
        await run.listener.showAmbientFinals([final], connection: run.connection, target: target, request: request)
        await run.listener.showAmbientFinals([prior], connection: run.connection, target: target)
        let heard = try await receiveFrame(on: run.socket, step: "long final")
        let context = try await receiveFrame(on: run.socket, step: "context")
        #expect(heard.payload == .control(.ambientFinal(targetID: target, final: final)))
        #expect(context.payload == .control(.ambientFinal(targetID: target, final: prior)))
        #expect(try await run.refusal(request) == heard.id)
        #expect(await run.listener.heardTurnCount(run.connection) == 0)
        await run.listener.replyHold.set(true, connection: run.connection)
        await run.listener.showAmbientFinals([prior], connection: run.connection, target: target)
        try await run.pair.boundedBarrier(step: "private connection receives no context")
        await run.listener.stop(reason: "synthetic complete")
    }
}
#endif
