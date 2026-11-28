#if os(macOS)
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .frozenGuardBudget) struct LocalOwnerClipTests {
    @Test func disconnectedOwnerSocketStillFinishesAndAuditsOnlyCountsAndReasons() async throws {
        let rig = try await DuckRig(script: AmbientPrivacySwitchTests.script())
        defer { rig.close() }
        let temp = TestScratch.directory.appendingPathComponent("rc-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: temp) }
        let socket = temp.appendingPathComponent("socket"), auditDir = temp.appendingPathComponent("audit")
        let audit = AuditLog(directory: auditDir)
        let endpoint = try LocalReplyEndpoint(socketURL: socket, destination: rig.env.listener, audit: audit)
        try await endpoint.start()
        let router = rig.env.router
        try #require(await eventually { router.activePipeline?.childStarted == true })
        let name = "unlogged-fixture"
        let bad = Data(#"{"kind":"record-clip","name":"../unlogged","seconds":1,"out":"elsewhere"}"#.utf8)
        #expect(try await submit(bad, socket: socket.path).ownerClip?.phase == .refused)
        // The helper reads the first line then closes the socket. Nobody waits on the CLI's connection.
        let request = try JSONEncoder().encode(LocalOwnerClipRequest(seconds: 2, name: name))
        #expect(try await submit(request, socket: socket.path).ownerClip?.phase == .started)
        let pcm = Data([0x51, 0x7a, 0x58, 0x21])
        try #require(await eventually { router.state.withLock { $0.ownerClipArmed } })
        router.ambientAudio(.segment(stream: rig.stream, sequence: 1, bytes: pcm))
        let out = rig.fake.directory.appendingPathComponent(".local/share/rightyo-fixtures/recordings/" + name + ".wav")
        let history = AuditHistory(directory: auditDir)
        try #require(await eventually {
            FileManager.default.fileExists(atPath: out.path)
                && (try? history.today(at: Date()).contains { $0.contains("clip_ended") }) == true
        })
        #expect(try Data(contentsOf: out).suffix(4) == pcm)
        let connection = try #require(rig.connection())
        let another = try JSONEncoder().encode(LocalOwnerClipRequest(seconds: 15, name: "discarded"))
        #expect(try await submit(another, socket: socket.path).ownerClip?.phase == .started)
        router.ambientPrivacy(true, connection: connection)
        try #require(await eventually {
            (try? history.today(at: Date()).contains { $0.contains("clip_discarded") }) == true
        })
        try await checkOutputs(rig: rig, output: out)
        try checkAudit(history)
        await endpoint.stop()
        router.ambientPrivacy(false, connection: connection)
        await rig.finish()
    }

    private func checkOutputs(rig: DuckRig, output: URL) async throws {
        let directory = output.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(files) == [output.lastPathComponent, OwnerClipFile.stageDirectoryName])
        let stage = directory.appendingPathComponent(OwnerClipFile.stageDirectoryName)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty)
        #expect(await rig.env.rig.adapter.contexts.isEmpty)
        #expect(await rig.env.rig.adapter.legacy.isEmpty)
        #expect(rig.allEvents().allSatisfy { !$0.contains("unlogged-fixture") && !$0.contains("QzX!") })
    }

    private func checkAudit(_ history: AuditHistory) throws {
        let lines = try history.today(at: Date())
        let records = try lines.map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
            .filter { $0.kind.hasPrefix("clip_") }
        #expect(records.map(\.kind) == [
            "clip_refused", "clip_started", "clip_publishing", "clip_ended", "clip_started", "clip_discarded"
        ])
        let fields: Set<String> = ["bytes", "duration_ms", "reason"]
        try #require(records.count == 6)
        #expect(Set(records[0].fields.keys) == fields)
        #expect(records.dropFirst().allSatisfy { Set($0.fields.keys) == fields.union(["clip_id"]) })
        let ids = records.map { $0.fields["clip_id"] }
        #expect(ids[1] == ids[2] && ids[2] == ids[3])
        #expect(ids[4] == ids[5] && ids[4] != ids[1])
        #expect(records.compactMap { $0.fields["reason"] } == [
            .string("invalidRequest"), .string("owner"), .string("ready"), .string("saved"),
            .string("owner"), .string("privacy")
        ])
        #expect(!lines.joined().contains("unlogged") && !lines.joined().contains("QzX!"))
    }
}
#endif
