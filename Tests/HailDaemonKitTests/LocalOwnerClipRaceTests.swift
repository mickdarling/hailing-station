#if os(macOS)
import Darwin
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget) struct LocalOwnerClipRaceTests {
    @Test func captureStartsOnlyAfterTheStartAuditAndNoticeFinish() async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 1)
        defer { rig.auditGate.release() }
        let notice = ObservedGate()
        let attempt = rig.run { response in
            #expect(response.ownerClip?.phase == .started)
            #expect((try? rig.auditKinds()) == ["clip_started"])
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
        #expect(report == .init(phase: .discarded, reason: change, durationMS: 0, bytes: 0))
        #expect(!rig.clockStarted)
        #expect(try rig.files().isEmpty)
        #expect(try rig.auditKinds() == ["clip_started", "clip_discarded"])
        await rig.finish()
    }

    @Test(arguments: [false, true])
    func aStagedClipWaitsForTheTerminalAppendAndIsDeletedWhenTheDayIsFull(_ fillDay: Bool) async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 2)
        defer { rig.auditGate.release() }
        let attempt = rig.run { _ in true }
        await rig.clock.waiting.wait()
        rig.feed([5, 6], sequence: 0)
        rig.clock.expire()
        await rig.auditGate.arrived.wait()
        let staged = try rig.files()
        #expect(staged.count == 1 && staged.first?.hasPrefix(".clip-") == true)
        #expect(!FileManager.default.fileExists(atPath: rig.home.output.path))
        #expect(try rig.auditKinds() == ["clip_started"])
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
            #expect(try rig.auditKinds() == ["clip_started"])
        } else {
            #expect(report == .init(phase: .ended, reason: "saved", durationMS: 1_000, bytes: 2))
            #expect(try rig.files() == ["example.wav"])
            #expect(try rig.auditKinds() == ["clip_started", "clip_ended"])
            #expect(try Data(contentsOf: rig.home.output).dropFirst(44) == Data([5, 6]))
        }
        try handle.close()
        await rig.finish()
    }

    @Test func claimingTheNameDuringTerminalAuditPreservesTheOtherFile() async throws {
        let rig = try await LocalClipRaceRig.make(blockAudit: 2)
        defer { rig.auditGate.release() }
        let attempt = rig.run { _ in true }
        await rig.clock.waiting.wait()
        rig.feed([5, 6], sequence: 0)
        rig.clock.expire()
        await rig.auditGate.arrived.wait()
        let competing = Data([10, 11])
        try competing.write(to: rig.home.output, options: .withoutOverwriting)
        rig.auditGate.release()
        let report = await attempt.value.ownerClip
        #expect(report == .init(phase: .discarded, reason: "exists", durationMS: 1_000, bytes: 2))
        #expect(try rig.files() == ["example.wav"])
        #expect(try Data(contentsOf: rig.home.output) == competing)
        #expect(try rig.auditKinds() == ["clip_started", "clip_ended", "clip_discarded"])
        await rig.finish()
    }
}

private struct LocalClipRaceRig {
    let ambient: ClipRouterRig
    let worker: DispatchQueue
    let home: OwnerClipTests.Home
    let clock: ClipTestClock
    let auditGate: ClipAuditGate
    let audit: AuditLog
    let endpoint: LocalReplyEndpoint
    let clip: OwnerClip
    var router: AmbientRightyoRouter { ambient.env.router }
    var armed: Bool { router.state.withLock { $0.ownerClipArmed } }
    var clockStarted: Bool { clock.waiting.count >= 1 }

    static func make(blockAudit: Int? = nil) async throws -> Self {
        let worker = DispatchQueue(label: "synthetic.local-clip")
        let ambient = try await ClipRouterRig.make(worker: worker)
        let home = try OwnerClipTests.Home()
        try #require(chmod(home.root.path, 0o700) == 0)
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let auditGate = ClipAuditGate(blockAudit)
        let audit = AuditLog(directory: home.root.appendingPathComponent("audit"), now: auditGate.now)
        let endpoint = try LocalReplyEndpoint(socketURL: home.root.appendingPathComponent("socket"),
                                              destination: ambient.env.listener, audit: audit)
        try ambient.env.router.reserveOwnerClip(clip)
        return Self(ambient: ambient, worker: worker, home: home, clock: clock, auditGate: auditGate,
                    audit: audit, endpoint: endpoint, clip: clip)
    }

    func run(sendStart: @escaping @Sendable (LocalReplyResponse) async -> Bool) -> Task<LocalReplyResponse, Never> {
        Task { await endpoint.finishOwnerClip(clip, router: router, sendStart: sendStart) }
    }

    func feed(_ bytes: [UInt8], sequence: Int) {
        ambient.feed(bytes, sequence: sequence)
        worker.sync {}
    }

    func auditKinds() throws -> [String] {
        let directory = audit.path(day: ClipAuditGate.day).deletingLastPathComponent()
        return try AuditHistory(directory: directory).today(at: ClipAuditGate.date)
            .map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)).kind }
            .filter { $0.hasPrefix("clip_") }
    }

    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: home.directory.path) }

    func finish() async {
        await ambient.finish()
        ambient.fake.cleanUp()
        home.remove()
    }
}

private final class ClipAuditGate: Sendable {
    static let date = Date(timeIntervalSince1970: 1_767_225_600)
    static let day = "2026-01-01"
    private let count = Mutex(0)
    private let blockedRecord: Int?
    private let gate = DispatchSemaphore(value: 0)
    let arrived = ObservedCounter()

    init(_ blockedRecord: Int?) { self.blockedRecord = blockedRecord }

    func now() -> Date {
        let current = count.withLock { state in
            state += 1
            return state
        }
        if current == blockedRecord {
            arrived.increment()
            gate.wait()
        }
        return Self.date
    }

    func release() { gate.signal() }
}
#endif
