#if os(macOS)
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailDaemonKit

/// #327 PR 2b-ii daemon composition test: running without `--ambient-target` follows selected sessions and logs
/// each stream's target id on `ambient_started`. Synthetic fake child only.
@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget) struct AmbientFollowSelectionDaemonTests {
    private final class EventBox: Sendable {
        let recorded = Mutex<[WebSocketListenerEvent]>([])
        func append(_ event: WebSocketListenerEvent) { recorded.withLock { $0.append(event) } }
        func startedCount() -> Int {
            recorded.withLock { $0.filter { $0.event == "ambient_started" }.count }
        }
    }

    private struct Harness {
        let listener: WebSocketListener
        let endpoint: LocalReplyEndpoint?
        let router: AmbientRightyoRouter
        let adapter: FakeAdapter
        let port: UInt16
        let events: EventBox
    }

    private func startHarness(fake: FakeRightyo, scratch: URL) async throws -> Harness {
        var policy = Policy()
        try policy.allow("tmux:a", binding: "binding-a", tier: .open)
        try policy.allow("tmux:b", binding: "binding-b", tier: .open)
        let (host, adapter) = try await sessionHost(
            targets: [AdapterTarget(name: "a", binding: "binding-a"), AdapterTarget(name: "b", binding: "binding-b")],
            policy: policy
        )
        let events = EventBox()
        var options = try ConnectionProbeDaemon.options([
            "--bind", "127.0.0.1", "--port", "1", "--personal-terminal",
            "--reply-socket", scratch.appendingPathComponent(LocalReplyEndpoint.socketName).path,
            "--single-terminal-reply-fallback",
            "--ambient-rightyo", fake.executable.path, "--ambient-rightyo-config", fake.config.path
        ])
        options.port = 0
        let auditDirectory = scratch.appendingPathComponent("audit")
        let audit = AuditLog(directory: auditDirectory)
        let (listener, endpoint) = try await ConnectionProbeDaemon.compose(
            options, host: host, hostName: "mac-test", audit: audit,
            timing: .init(eofGrace: 20, termGrace: 20), log: { events.append($0) }
        )
        let port = try await listener.start()
        try await endpoint?.start()
        let router = try #require((await listener.ambient) as? AmbientRightyoRouter)
        return Harness(listener: listener, endpoint: endpoint, router: router, adapter: adapter, port: port,
                       events: events)
    }

    @Test func composedDaemonWithoutAmbientTargetFollowsTwoSessionsAndAuditsTarget() async throws {
        let fake = try FakeRightyo("""
            /usr/bin/wc -c > /dev/null
            /usr/bin/sed -e "s/tool-demo/$7/g" \
              -e 's/"provenance": "synthetic"/"provenance": "live-microphone"/g' events.jsonl
            """)
        defer { fake.cleanUp() }
        try fake.install(fixture: "tool-events.jsonl")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-327-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let harness = try await startHarness(fake: fake, scratch: scratch)
        let pair = try await FallbackSocketPair.boundedConnect(port: harness.port, selecting: ["tmux:a"])
        defer { pair.close() }
        #expect(harness.router.status().target == nil)
        let segA = sessionFrame(target: "tmux:a", payload: .audio(ambientSegment(stream: UUID(), sequence: 0,
                                                                                 isFinal: true)))
        let segB = sessionFrame(target: "tmux:b", payload: .audio(ambientSegment(stream: UUID(), sequence: 0,
                                                                                 isFinal: true)))
        try await recipientSocketSend(segA, on: pair.sockets[0])
        try await pair.boundedBarrier(step: "first session ambient")
        await harness.router.settle()
        try await recipientSocketSend(sessionFrame(payload: .control(.select(targetID: "tmux:b"))), on: pair.sockets[0])
        try await recipientSocketSend(segB, on: pair.sockets[0])
        try await pair.boundedBarrier(step: "second session ambient")
        await harness.router.settle()
        let deliveries = await harness.adapter.deliveries
        #expect(deliveries.map(\.target) == ["a", "b"] && deliveries.map(\.binding) == ["binding-a", "binding-b"])
        #expect(harness.events.startedCount() == 2)
        let history = try AuditHistory(directory: scratch.appendingPathComponent("audit")).today()
        #expect(history.contains { $0.contains("ambient-dispatch") && $0.contains("tmux:a") })
        #expect(history.contains { $0.contains("ambient-dispatch") && $0.contains("tmux:b") })
        await harness.endpoint?.stop()
        await harness.listener.stop(reason: "synthetic test complete")
    }
}
#endif
