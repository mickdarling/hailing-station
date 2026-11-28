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
        // Publication work has ended. The WAV receipt can now be recovered by a different writer.
        await log.releaseClipOwnership(id)
        let nextDay = date.addingTimeInterval(86_400)
        let restarted = AuditLog(directory: root, now: { nextDay })
        try await restarted.reconcileOwnerClips { [id: day] }
        try await restarted.reconcileOwnerClips { [id: day] }
        let history = AuditHistory(directory: root)
        let records = try history.tail().map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
        let outcomes = records.filter { $0.kind == "clip_ended" }
        #expect(outcomes.count == 1)
        #expect(outcomes.first?.fields["clip_id"] == .string(id.uuidString))
        #expect(outcomes.first?.fields["reason"] == .string("saved"))
    }

    @Test(arguments: [AuditEvent.ClipPhase.requested, .started, .publishing])
    func aRestartClosesAnInterruptedClipExactlyOnce(_ lastPhase: AuditEvent.ClipPhase) async throws {
        let root = TestScratch.url("clip-requests")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = AuditLog.earliestDate
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let clock = ClipTestClock()
        defer { clock.expire() }
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let id = try await writeInterruptedClip(in: root, at: date, lastPhase: lastPhase, clip: clip)
        let nextDay = date.addingTimeInterval(86_400)
        let restarted = AuditLog(directory: root, now: { nextDay })
        try await restarted.reconcileOwnerClips { [:] }
        try await restarted.reconcileOwnerClips { [:] }
        let records = try clipRecords(in: root, id: id)
        let (beforeInterrupt, reason) = switch lastPhase {
        case .requested: (["clip_requested"], "armingUnknown")
        case .started: (["clip_requested", "clip_started"], "abandoned")
        default: (["clip_requested", "clip_started", "clip_publishing"], "publicationInterrupted")
        }
        #expect(records.map(\.kind) == beforeInterrupt + ["clip_interrupted"])
        #expect(records.last?.fields == [
            "clip_id": .string(id.uuidString), "reason": .string(reason)
        ])
        clip.discard(.streamChanged)
        #expect(await clip.result().bytes == 2)
    }

    @Test func recoverySkipsALiveReservationAfterItsWriterDropsTheDayLock() async throws {
        let root = TestScratch.url("clip-writer-ownership")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = AuditLog.earliestDate
        let first = AuditLog(directory: root, now: { date })
        let id = try await first.beginOwnerClip(durationMS: 1_000)
        try await first.recordClipStarted(durationMS: 1_000, reservation: id)
        await first.setSynchronizeForTesting { _ in -1 }
        await #expect(throws: AuditLogError.self) { try await first.record(.denied(target: "synthetic")) }
        let second = AuditLog(directory: root, now: { date })
        try await second.reconcileOwnerClips { [:] }
        #expect(try clipRecords(in: root, id: id).map(\.kind) == ["clip_requested", "clip_started"])

        await first.setSynchronizeForTesting { fsync($0) }
        try await first.recordClipPublishing(
            .ownerClip(.publishing, durationMS: 1_000, bytes: 2, reason: "ready"), reservation: id
        )
        try await first.recordClipTerminal(
            .ownerClip(.ended, durationMS: 1_000, bytes: 2, reason: "saved"), reservation: id
        )
        #expect(try clipRecords(in: root, id: id).map(\.kind)
            == ["clip_requested", "clip_started", "clip_publishing", "clip_ended"])
    }

    private func writeInterruptedClip(
        in root: URL, at date: Date, lastPhase: AuditEvent.ClipPhase, clip: OwnerClip
    ) async throws -> UUID {
        let log = AuditLog(directory: root, now: { date })
        let id = try await log.beginOwnerClip(durationMS: 1_000)
        clip.start()
        clip.append(Data([1, 2]), offset: 0, count: 2)
        if lastPhase != .requested { try await log.recordClipStarted(durationMS: 1_000, reservation: id) }
        if lastPhase == .publishing {
            try await log.recordClipPublishing(
                .ownerClip(.publishing, durationMS: 1_000, bytes: 2, reason: "ready"), reservation: id
            )
        }
        return id
    }

    private func clipRecords(in root: URL, id: UUID) throws -> [AuditRecord] {
        try AuditHistory(directory: root).tail()
            .map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
            .filter { $0.fields["clip_id"] == .string(id.uuidString) }
    }
}
#endif
