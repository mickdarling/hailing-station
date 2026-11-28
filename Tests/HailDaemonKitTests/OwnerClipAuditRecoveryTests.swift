#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct OwnerClipAuditRecoveryTests {
    @Test(arguments: [false, true])
    func recoveryRepairsShortWritesAndDoesNotDuplicateACompleteUnsyncedOutcome(_ completedWrite: Bool) async throws {
        let root = TestScratch.url("clip-audit-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = AuditLog.earliestDate
        let log = AuditLog(directory: root, now: { date })
        let id = try await log.beginOwnerClip(.ownerClip(.started, durationMS: 1_000, bytes: 0, reason: "owner"))
        let intent = try await log.recordClipPublishing(
            .ownerClip(.publishing, durationMS: 1_000, bytes: 2, reason: "ready"), reservation: id
        )
        #expect(intent.fields["clip_id"] == .string(id.uuidString))
        if completedWrite {
            await log.setSynchronizeForTesting { _ in -1 }
        } else {
            await log.setClipOutcomeWriteForTesting { Darwin.write($0, $1.baseAddress, 7) }
        }
        await #expect(throws: AuditLogError.self) {
            try await log.recordClipTerminal(
                .ownerClip(.ended, durationMS: 1_000, bytes: 2, reason: "saved"), reservation: id
            )
        }
        let day = AuditChain.day(of: date)
        let file = log.path(day: day)
        #expect(try AuditLog.verify(fileAt: file, day: day).count == (completedWrite ? 4 : 3))
        let nextDay = date.addingTimeInterval(86_400)
        let restarted = AuditLog(directory: root, now: { nextDay })
        try await restarted.reconcilePublishedClips([id: day])
        try await restarted.reconcilePublishedClips([id: day])
        let history = AuditHistory(directory: root)
        let records = try history.tail().map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
        let outcomes = records.filter { $0.kind == "clip_ended" }
        #expect(outcomes.count == 1)
        #expect(outcomes.first?.fields["clip_id"] == .string(id.uuidString))
        #expect(outcomes.first?.fields["reason"] == .string("saved"))
    }
}
#endif
