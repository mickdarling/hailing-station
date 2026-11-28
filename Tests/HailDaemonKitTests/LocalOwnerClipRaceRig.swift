#if os(macOS)
import Darwin
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit

struct LocalClipRaceRig {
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

    static func make(blockAudit: Int? = nil, byteLimit: Int? = nil) async throws -> Self {
        let worker = DispatchQueue(label: "synthetic.local-clip")
        let ambient = try await ClipRouterRig.make(worker: worker)
        let home = try OwnerClipTests.Home()
        try #require(chmod(home.root.path, 0o700) == 0)
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let auditGate = ClipAuditGate(blockAudit)
        let audit = AuditLog(directory: home.root.appendingPathComponent("audit"), now: auditGate.now)
        if let byteLimit { await audit.setByteLimitForTesting(byteLimit) }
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

    func auditKinds() throws -> [String] { try clipRecords().map(\.kind) }

    func clipRecords() throws -> [AuditRecord] {
        let directory = audit.path(day: ClipAuditGate.day).deletingLastPathComponent()
        return try AuditHistory(directory: directory).today(at: ClipAuditGate.date)
            .map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
            .filter { $0.kind.hasPrefix("clip_") }
    }

    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: home.directory.path) }

    func finish() async {
        await ambient.finish()
        ambient.fake.cleanUp()
        home.remove()
    }
}

final class ClipAuditGate: Sendable {
    static let date = Date(timeIntervalSince1970: 1_767_225_600)
    static let day = "2026-01-01"
    private let records: Mutex<(count: Int, block: Int?)>
    private let gate = DispatchSemaphore(value: 0)
    let arrived = ObservedCounter()

    init(_ blockedRecord: Int?) { records = Mutex((0, blockedRecord)) }

    func blockNext() { records.withLock { $0.block = $0.count + 1 } }

    func now() -> Date {
        let paused = records.withLock { state in
            state.count += 1
            return state.count == state.block
        }
        if paused {
            arrived.increment()
            gate.wait()
        }
        return Self.date
    }

    func release() { gate.signal() }
}
#endif
