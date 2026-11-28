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
        let id = try await log.beginOwnerClip(durationMS: 1_000)
        try await log.recordClipStarted(durationMS: 1_000, reservation: id)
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
        #expect(try AuditLog.verify(fileAt: file, day: day).count == (completedWrite ? 5 : 4))
        let nextDay = date.addingTimeInterval(86_400)
        let restarted = AuditLog(directory: root, now: { nextDay })
        try await restarted.reconcileOwnerClips([id: day])
        try await restarted.reconcileOwnerClips([id: day])
        let history = AuditHistory(directory: root)
        let records = try history.tail().map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
        let outcomes = records.filter { $0.kind == "clip_ended" }
        #expect(outcomes.count == 1)
        #expect(outcomes.first?.fields["clip_id"] == .string(id.uuidString))
        #expect(outcomes.first?.fields["reason"] == .string("saved"))
    }

    @Test(arguments: [false, true])
    func aRestartClosesAnUnmatchedRequestExactlyOnce(_ armed: Bool) async throws {
        let root = TestScratch.url("clip-requests")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = AuditLog.earliestDate
        let id = try await writeInterruptedRequest(in: root, at: date, armed: armed)
        let nextDay = date.addingTimeInterval(86_400)
        let restarted = AuditLog(directory: root, now: { nextDay })
        try await restarted.reconcileOwnerClips([:])
        try await restarted.reconcileOwnerClips([:])
        let records = try AuditHistory(directory: root).tail()
            .map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
            .filter { $0.fields["clip_id"] == .string(id.uuidString) }
        #expect(records.map(\.kind) == (armed
            ? ["clip_requested", "clip_started", "clip_discarded"] : ["clip_requested", "clip_refused"]))
        #expect(records.last?.fields == [
            "clip_id": .string(id.uuidString), "duration_ms": .int(0), "bytes": .int(0), "reason": .string("abandoned")
        ])
    }

    private func writeInterruptedRequest(in root: URL, at date: Date, armed: Bool) async throws -> UUID {
        let log = AuditLog(directory: root, now: { date })
        let id = try await log.beginOwnerClip(durationMS: 1_000)
        if armed { try await log.recordClipStarted(durationMS: 1_000, reservation: id) }
        return id
    }
}
#endif
