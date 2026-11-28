#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.timeLimit(.minutes(1))) struct OwnerClipStartupRecoveryTests {
    enum Failure: CaseIterable, Sendable { case unsafeDirectory, reconciliation }

    @Test(arguments: Failure.allCases)
    func aRecoveryFailureLeavesBothListenersUpAndRefusesClips(_ failure: Failure) async throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        try #require(chmod(home.root.path, 0o700) == 0)
        let auditDir = home.root.appendingPathComponent("audit")
        let socket = home.root.appendingPathComponent("socket")
        try await prepareFailure(failure, home: home, auditDir: auditDir)
        let gate = ClipAuditGate(failure == .reconciliation ? 1 : nil)
        defer { gate.release() }
        let diagnostics = AsyncStream<WebSocketListenerEvent>.makeStream()
        let log: @Sendable (WebSocketListenerEvent) -> Void = { diagnostics.continuation.yield($0) }
        try await LocalReplyEndpoint.withOwnerClipRecovery(home: home.root, log: log) {
            let audit = AuditLog(directory: auditDir, now: gate.now)
            if failure == .reconciliation { await gate.arrived.wait() }
            try await withListeners(audit: audit, socket: socket) {
                try await confirmSocketWorks(socket)
                if failure == .reconciliation {
                    try await confirmRefusal("recoveryPending", socket: socket)
                    gate.release()
                }
                var events = diagnostics.stream.makeAsyncIterator()
                let event = await events.next()
                #expect(event == .init(event: "clip_recovery_failed",
                    detail: failure == .unsafeDirectory ? "unsafeDirectory" : "reconciliationFailed"))
                try await confirmRefusal("recoveryFailed", socket: socket)
                try await confirmSocketWorks(socket)
            }
        }
        switch failure {
        case .unsafeDirectory:
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.directory.path).isEmpty)
        case .reconciliation:
            #expect(try home.recordings() == ["example.wav"])
        }
    }

    @Test func startupClosesARequestEvenWhenRecordingsAreMissing() async throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let auditDir = home.root.appendingPathComponent("audit")
        let id = try await writeUnarmedRequest(to: auditDir)
        let audit = AuditLog(directory: auditDir, now: { ClipAuditGate.date })
        try await LocalReplyEndpoint.recoverOwnerClips(home: home.root, audit: audit)
        let records = try AuditHistory(directory: auditDir).today(at: ClipAuditGate.date)
            .map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
            .filter { $0.fields["clip_id"] == .string(id.uuidString) }
        #expect(records.map(\.kind) == ["clip_requested", "clip_interrupted"])
        #expect(records.last?.fields == ["clip_id": .string(id.uuidString), "reason": .string("armingUnknown")])
        #expect(!FileManager.default.fileExists(atPath: home.directory.path))
    }

    @Test func startupClosesAPublicationInterruptedBeforeRenameAndRemovesTheStage() async throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let auditDir = home.root.appendingPathComponent("audit")
        let id = try await leavePublicationBeforeRename(home, auditDir: auditDir)
        let audit = AuditLog(directory: auditDir, now: { ClipAuditGate.date })
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.staging.path).count == 1)
        try await LocalReplyEndpoint.recoverOwnerClips(home: home.root, audit: audit)
        try await LocalReplyEndpoint.recoverOwnerClips(home: home.root, audit: audit)
        #expect(try home.recordings().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.output.path))
        let records = try AuditHistory(directory: auditDir).today(at: ClipAuditGate.date)
            .map { try JSONDecoder().decode(AuditRecord.self, from: Data($0.utf8)) }
            .filter { $0.fields["clip_id"] == .string(id.uuidString) }
        #expect(records.map(\.kind) == ["clip_requested", "clip_started", "clip_publishing", "clip_interrupted"])
        #expect(records.last?.fields == [
            "clip_id": .string(id.uuidString), "reason": .string("publicationInterrupted")
        ])
    }

    private func leavePublicationBeforeRename(_ home: OwnerClipTests.Home, auditDir: URL) async throws -> UUID {
        let writer = AuditLog(directory: auditDir, now: { ClipAuditGate.date })
        let id = try await writer.beginOwnerClip(durationMS: 1_000)
        try await writer.recordClipStarted(durationMS: 1_000, reservation: id)
        let file = try OwnerClipFile(name: "example", home: home.root)
        let staged = try file.stage(Data([1, 2]))
        let intent = AuditEvent.ownerClip(.publishing, durationMS: 1_000, bytes: 2, reason: "ready")
        try await writer.recordClipPublishing(intent, reservation: id)
        let receipt = Array((ClipAuditGate.day + id.uuidString).utf8)
        let status = receipt.withUnsafeBytes {
            fsetxattr(staged.descriptor, "com.mickdarling.hailing-station.pending-clip-audit",
                      $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }
        try #require(status == 0)
        let entry = try #require(FileManager.default.contentsOfDirectory(atPath: home.staging.path).first)
        // Leave the staged inode behind without invoking normal publication or staged cleanup.
        let orphan = home.staging.appendingPathComponent(".clip-" + UUID().uuidString)
        try FileManager.default.moveItem(at: home.staging.appendingPathComponent(entry), to: orphan)
        return id
    }

    private func withListeners(audit: AuditLog, socket: URL, run: () async throws -> Void) async throws {
        let host = try await RecipientTestRig.make().host
        let options = ConnectionProbeDaemon.Options(address: "127.0.0.1", port: 0,
            authorizer: PersonalTerminalAuthorizer(), personalTerminal: socket)
        let (listener, reply) = try await ConnectionProbeDaemon.compose(
            options, host: host, hostName: "mac-test", audit: audit, log: { _ in }
        )
        let endpoint = try #require(reply)
        do {
            #expect(try await listener.start() > 0)
            try await endpoint.start()
            try await run()
        } catch {
            await endpoint.stop()
            await listener.stop(reason: "test failed")
            throw error
        }
        await endpoint.stop()
        await listener.stop(reason: "test finished")
    }

    private func prepareFailure(_ failure: Failure, home: OwnerClipTests.Home, auditDir: URL) async throws {
        switch failure {
        case .unsafeDirectory:
            try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true)
            try #require(chmod(home.directory.path, 0o755) == 0)
        case .reconciliation:
            _ = try await writeUnarmedRequest(to: auditDir)
            let file = try OwnerClipFile(name: "example", home: home.root)
            let staged = try file.stage(Data([1, 2]))
            // A structurally valid publication receipt whose ID has no publication event.
            let receipt = Array((ClipAuditGate.day + UUID().uuidString).utf8)
            let status = receipt.withUnsafeBytes {
                fsetxattr(staged.descriptor, "com.mickdarling.hailing-station.pending-clip-audit",
                          $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }
            try #require(status == 0)
            try staged.publish()
        }
    }

    private func writeUnarmedRequest(to auditDir: URL) async throws -> UUID {
        let writer = AuditLog(directory: auditDir, now: { ClipAuditGate.date })
        return try await writer.beginOwnerClip(durationMS: 1_000)
    }

    private func confirmSocketWorks(_ socket: URL) async throws {
        let response = try await submit(Data(#"{"kind":"voice-guards","action":"status"}"#.utf8), socket: socket.path)
        #expect(response.voiceGuards != nil)
    }

    private func confirmRefusal(_ reason: String, socket: URL) async throws {
        let request = try JSONEncoder().encode(LocalOwnerClipRequest(seconds: 1, name: "synthetic"))
        let response = try await submit(request, socket: socket.path)
        #expect(response.ownerClip == .init(phase: .refused, reason: reason, durationMS: 0, bytes: 0))
    }
}
#endif
