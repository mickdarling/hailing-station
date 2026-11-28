#if os(macOS)
import Darwin
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget) struct LocalOwnerClipRaceTests {
    @Test func captureStartsOnlyAfterTheRequestAuditAndNoticeFinish() async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 1)
        defer { rig.auditGate.release() }
        let notice = ObservedGate()
        let attempt = rig.run { response in
            #expect(response.ownerClip?.phase == .requested)
            #expect((try? rig.auditKinds()) == ["clip_requested"])
            await notice.pause()
            return true
        }
        await rig.auditGate.arrived.wait()
        rig.feed([1, 2], sequence: 0)
        rig.clock.advance(.seconds(5))
        #expect(!rig.armed && !rig.clockStarted)
        let another = try OwnerClip(seconds: 1, name: "busy", home: rig.home.root)
        #expect(throws: OwnerClip.Failure.busy) { try rig.router.reserveOwnerClip(another) }
        rig.auditGate.release()
        await notice.arrivals.wait()
        rig.feed([3, 4], sequence: 1)
        #expect(!rig.armed && !rig.clockStarted)
        await notice.releaseAll()
        await rig.clock.waiting.wait()
        rig.feed([5, 6], sequence: 2)
        rig.clock.expire()
        let report = await attempt.value.ownerClip
        #expect(report == .init(phase: .ended, reason: "saved", durationMS: 1_000, bytes: 2))
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started", "clip_publishing", "clip_ended"])
        #expect(try Data(contentsOf: rig.home.output).dropFirst(44) == Data([5, 6]))
        await rig.finish()
    }

    @Test(arguments: ["privacy", "streamChanged"])
    func theReservationIsRecheckedAfterTheNotice(_ change: String) async throws {
        let rig = try await LocalClipRaceRig.make()
        let notice = ObservedGate()
        let attempt = rig.run { _ in
            await notice.pause()
            return true
        }
        await notice.arrivals.wait()
        if change == "privacy" {
            rig.router.ambientPrivacyPreArm(connection: UUID())
        } else {
            let old = rig.router.activePipeline
            await rig.ambient.replace(worker: rig.worker)
            #expect(rig.router.activePipeline !== old && rig.router.activePipeline?.childStarted == true)
        }
        await notice.releaseAll()
        let report = await attempt.value.ownerClip
        #expect(report == .init(phase: .refused, reason: change, durationMS: 0, bytes: 0))
        #expect(!rig.armed && !rig.clockStarted)
        #expect(try rig.files().isEmpty)
        let records = try rig.clipRecords()
        #expect(records.map(\.kind) == ["clip_requested", "clip_refused"])
        let id = try #require(records.first?.fields["clip_id"])
        #expect(records.last?.fields == [
            "clip_id": id, "duration_ms": .int(0), "bytes": .int(0), "reason": .string(change)
        ])
        await rig.finish()
    }

    @Test(arguments: [false, true])
    func aStagedClipWaitsForThePublicationAuditAndIsDiscardedWhenItFails(_ fillDay: Bool) async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 3)
        defer { rig.auditGate.release() }
        let attempt = rig.run { _ in true }
        await rig.clock.waiting.wait()
        rig.feed([5, 6], sequence: 0)
        rig.clock.expire()
        await rig.auditGate.arrived.wait()
        let stage = try FileManager.default.attributesOfItem(atPath: rig.home.staging.path)
        #expect(stage[.posixPermissions] as? Int == 0o700)
        let staged = try FileManager.default.contentsOfDirectory(atPath: rig.home.staging.path)
        #expect(staged.count == 1 && staged[0].hasPrefix(".clip-"))
        #expect(!FileManager.default.fileExists(atPath: rig.home.output.path))
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started"])
        let day = rig.audit.path(day: ClipAuditGate.day)
        let handle = try FileHandle(forWritingTo: day)
        let length = try handle.seekToEnd()
        if fillDay { #expect(ftruncate(handle.fileDescriptor, off_t(AuditLog.maxBytes)) == 0) }
        rig.auditGate.release()
        let report = await attempt.value.ownerClip
        if fillDay {
            try handle.truncate(atOffset: length)
            #expect(report == .init(phase: .discarded, reason: "auditFailure", durationMS: 1_000, bytes: 2))
            #expect(try rig.files().isEmpty)
            #expect(try rig.auditKinds() == ["clip_requested", "clip_started"])
        } else {
            #expect(report == .init(phase: .ended, reason: "saved", durationMS: 1_000, bytes: 2))
            #expect(try rig.files() == ["example.wav"])
            #expect(try rig.auditKinds() == ["clip_requested", "clip_started", "clip_publishing", "clip_ended"])
            #expect(try Data(contentsOf: rig.home.output).dropFirst(44) == Data([5, 6]))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.home.staging.path).isEmpty)
        try handle.close()
        await rig.finish()
    }

    @Test func theSavedAuditFollowsTheExclusiveRename() async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 4)
        defer { rig.auditGate.release() }
        let attempt = rig.run { _ in true }
        await rig.clock.waiting.wait()
        rig.feed([5, 6], sequence: 0)
        rig.clock.expire()
        await rig.auditGate.arrived.wait()
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started", "clip_publishing"])
        #expect(try Data(contentsOf: rig.home.output).dropFirst(44) == Data([5, 6]))
        rig.auditGate.release()
        #expect(await attempt.value.ownerClip?.reason == "saved")
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started", "clip_publishing", "clip_ended"])
        await rig.finish()
    }

    @Test func collisionDuringPublicationAuditKeepsAReservedTruthfulTerminalRecord() async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 2, byteLimit: 4_096)
        defer { rig.auditGate.release() }
        let attempt = rig.run { _ in true }
        await rig.clock.waiting.wait()
        await rig.auditGate.arrived.wait()
        rig.auditGate.release()
        var full = false
        for _ in 0..<32 {
            do { try await rig.audit.record(.denied(target: "tmux:synthetic")) } catch {
                full = true
                break
            }
        }
        #expect(full)
        rig.auditGate.blockNext()
        rig.feed([5, 6], sequence: 0)
        rig.clock.expire()
        await rig.auditGate.arrived.wait(for: 2)
        let competing = Data([10, 11])
        try competing.write(to: rig.home.output, options: .withoutOverwriting)
        rig.auditGate.release()
        let report = await attempt.value.ownerClip
        #expect(report == .init(phase: .discarded, reason: "exists", durationMS: 1_000, bytes: 2))
        #expect(try rig.files() == ["example.wav"])
        #expect(try Data(contentsOf: rig.home.output) == competing)
        let records = try rig.clipRecords()
        #expect(records.map(\.kind) == ["clip_requested", "clip_started", "clip_publishing", "clip_discarded"])
        #expect(records.map { $0.fields["reason"] } == [
            .string("owner"), .string("owner"), .string("ready"), .string("exists")
        ])
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.home.staging.path).isEmpty)
        await rig.finish()
    }
}

extension LocalOwnerClipRaceTests {
    @Test func aTerminalWriteFailureAfterRenameReportsFailureAndRecoversOnStartup() async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 4)
        defer { rig.auditGate.release() }
        await rig.audit.setClipOutcomeWriteForTesting { _, _ in -1 }
        let attempt = rig.run { _ in true }
        await rig.clock.waiting.wait()
        rig.feed([5, 6], sequence: 0)
        rig.clock.expire()
        await rig.auditGate.arrived.wait()
        let pcm = Data([5, 6])
        #expect(try Data(contentsOf: rig.home.output).dropFirst(44) == pcm)
        let id = try #require(try rig.clipRecords().last?.fields["clip_id"])
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started", "clip_publishing"])
        rig.auditGate.release()
        #expect(await attempt.value.ownerClip
            == .init(phase: .publishing, reason: "auditOutcomePending", durationMS: 1_000, bytes: 2))
        #expect(try rig.auditKinds() == ["clip_requested", "clip_started", "clip_publishing"])
        let auditDirectory = await rig.audit.directory
        let audit = AuditLog(directory: auditDirectory, now: { ClipAuditGate.date })
        try await LocalReplyEndpoint.recoverOwnerClips(home: rig.home.root, audit: audit)
        try await LocalReplyEndpoint.recoverOwnerClips(home: rig.home.root, audit: audit)
        let records = try rig.clipRecords()
        #expect(records.map(\.kind) == ["clip_requested", "clip_started", "clip_publishing", "clip_ended"])
        #expect(records.map { $0.fields["clip_id"] } == [id, id, id, id])
        #expect(records.last?.fields["reason"] == .string("saved"))
        #expect(try Data(contentsOf: rig.home.output).dropFirst(44) == pcm)
        await rig.finish()
    }
}
#endif
