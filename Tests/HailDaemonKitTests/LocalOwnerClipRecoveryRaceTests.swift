#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.timeLimit(.minutes(1)), .frozenGuardBudget) struct LocalOwnerClipRecoveryRaceTests {
    @Test func anotherWritersRecoveryLeavesTheLiveCaptureToPublishOnce() async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 2)
        defer { rig.auditGate.release() }
        let attempt = rig.run { _ in true }
        await rig.clock.waiting.wait()
        rig.feed([5, 6], sequence: 0)
        // Wait for the durable start, then drop the first day lock on an unrelated write.
        await rig.auditGate.arrived.wait()
        rig.auditGate.release()
        await rig.audit.setSynchronizeForTesting { _ in -1 }
        let id = try #require(try rig.clipRecords().last?.fields["clip_id"])
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started"])
        await #expect(throws: AuditLogError.self) { try await rig.audit.record(.denied(target: "synthetic")) }
        let auditDirectory = await rig.audit.directory
        let second = AuditLog(directory: auditDirectory, now: { ClipAuditGate.date })
        try await LocalReplyEndpoint.recoverOwnerClips(home: rig.home.root, audit: second)
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started"])
        #expect(try rig.files().isEmpty)

        await rig.audit.setSynchronizeForTesting { fsync($0) }
        rig.clock.expire()
        #expect(await attempt.value.ownerClip?.phase == .ended)
        let records = try rig.clipRecords()
        #expect(records.map(\.kind) == ["clip_requested", "clip_started", "clip_publishing", "clip_ended"])
        #expect(records.map { $0.fields["clip_id"] } == [id, id, id, id])
        #expect(try Data(contentsOf: rig.home.output).dropFirst(44) == Data([5, 6]))
        await rig.finish()
    }
}
#endif
