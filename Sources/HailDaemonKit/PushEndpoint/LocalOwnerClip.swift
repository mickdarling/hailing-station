// The owner endpoint and its startup recovery share the clip publication lifecycle.
// swiftlint:disable file_length
public import Foundation
#if os(macOS)
import Darwin
#endif
import Network
import Synchronization

/// Owner-local only. The device protocol has no recording request or recording-state message.
public struct LocalOwnerClipRequest: Codable, Sendable {
    public static let kind = "record-clip"
    public let kind: String
    public let seconds: Int
    public let name: String
    public init(seconds: Int, name: String) {
        kind = Self.kind
        self.seconds = seconds
        self.name = name
    }
}

public struct LocalOwnerClipReport: Codable, Sendable, Equatable {
    public let phase: AuditEvent.ClipPhase
    public let reason: String
    public let durationMS: Int
    public let bytes: Int

    var auditEvent: AuditEvent { .ownerClip(phase, durationMS: durationMS, bytes: bytes, reason: reason) }
}

#if os(macOS)
extension WebSocketListener {
    func ownerClipRouter() throws -> AmbientRightyoRouter {
        guard !stopped, let router = ambient as? AmbientRightyoRouter else { throw OwnerClip.Failure.privacy }
        return router
    }
}

extension LocalReplyEndpoint {
    func submitOwnerClip(_ data: Data, from client: LocalReplyConnection) async {
        guard !Task.isCancelled, !stopped, connections[client.id] != nil else { return retire(client.id) }
        let recovery = audit.clipRecovery.withLock { $0 }
        switch recovery {
        case .ready: break
        case .pending:
            return await respond(.clip(.init(phase: .refused, reason: recovery.rawValue, durationMS: 0, bytes: 0)),
                                 to: client)
        case .failed: return await refuseOwnerClip(recovery.rawValue, client: client)
        }
        guard data.count <= 1_024, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["kind", "name", "seconds"],
              let request = try? JSONDecoder().decode(LocalOwnerClipRequest.self, from: data),
              request.kind == LocalOwnerClipRequest.kind else {
            return await refuseOwnerClip("invalidRequest", client: client)
        }
        do {
            guard let listener = destination as? WebSocketListener else { throw OwnerClip.Failure.privacy }
            let router = try await listener.ownerClipRouter()
            let clip = try OwnerClip(seconds: request.seconds, name: request.name,
                                     home: router.configuration.ownerClipHome)
            try Task.checkCancellation()
            try router.reserveOwnerClip(clip)
            let response = await finishOwnerClip(clip, router: router) { response in
                await Self.sendClipStart(response, to: client)
            }
            if connections[client.id] != nil { await respond(response, to: client) }
        } catch let reason as OwnerClip.Failure {
            await refuseOwnerClip(reason.rawValue, client: client)
        } catch let reason as OwnerClipFile.Failure {
            await refuseOwnerClip(reason.rawValue, client: client)
        } catch { retire(client.id) }
    }

    private static func sendClipStart(_ response: LocalReplyResponse, to client: LocalReplyConnection) async -> Bool {
        guard let notice = try? JSONEncoder().encode(response) else { return false }
        return await withCheckedContinuation { completion in
            client.connection.send(content: notice + Data([10]), completion: .contentProcessed { error in
                completion.resume(returning: error == nil)
            })
        }
    }

    /// The slot is reserved while the audit and notice complete. Only arming starts the clock and attaches the tee.
    func finishOwnerClip(_ clip: OwnerClip, router: AmbientRightyoRouter,
                         sendStart: @Sendable (LocalReplyResponse) async -> Bool) async -> LocalReplyResponse {
        defer { router.releaseOwnerClip(clip) }
        let duration = clip.seconds * 1_000
        let request = LocalOwnerClipReport(phase: .requested, reason: "owner", durationMS: duration, bytes: 0)
        guard let reservation = try? await audit.beginOwnerClip(durationMS: duration) else {
            return .clip(.init(phase: .refused, reason: "auditFailure", durationMS: 0, bytes: 0))
        }
        guard !Task.isCancelled, await sendStart(.clip(request)), !Task.isCancelled else {
            return await refuseReservedClip(.streamChanged, reservation: reservation)
        }
        do {
            try router.armOwnerClip(clip)
        } catch {
            return await refuseReservedClip((error as? OwnerClip.Failure) ?? .streamChanged, reservation: reservation)
        }
        do {
            try await audit.recordClipStarted(durationMS: duration, reservation: reservation)
        } catch {
            clip.discard(.streamChanged)
            return await completeOwnerClip(.init(reason: "auditFailure", milliseconds: 0, bytes: 0),
                                           staged: nil, reservation: reservation)
        }
        // An armed clip's decision and cleanup outlive the requesting socket.
        let (result, staged) = await Task { await clip.stageResult() }.value
        return await completeOwnerClip(result, staged: staged, reservation: reservation)
    }

    private func refuseReservedClip(_ reason: OwnerClip.Failure, reservation: UUID) async -> LocalReplyResponse {
        let report = LocalOwnerClipReport(phase: .refused, reason: reason.rawValue, durationMS: 0, bytes: 0)
        do {
            try await audit.recordClipTerminal(report.auditEvent, reservation: reservation)
            return .clip(report)
        } catch {
            await audit.releaseClipReservation(reservation)
            return .clip(.init(phase: .refused, reason: "auditFailure", durationMS: 0, bytes: 0))
        }
    }

    private func completeOwnerClip(
        _ result: OwnerClip.Result, staged: OwnerClipFile.Staged?, reservation: UUID
    ) async -> LocalReplyResponse {
        let outcome = if let staged {
            await publishClip(staged, result: result, reservation: reservation)
        } else { result }
        let report = Self.terminalClipReport(outcome)
        do {
            if outcome.saved, let staged, fsync(staged.directory) != 0 { throw OwnerClipFile.Failure.writeFailed }
            try await audit.recordClipTerminal(report.auditEvent, reservation: reservation)
        } catch {
            // A published WAV carries the pending id across a restart. Preserve its reserved audit space.
            if outcome.saved {
                await audit.releaseClipOwnership(reservation)
                return .clip(.init(phase: .publishing, reason: "auditOutcomePending",
                                   durationMS: result.milliseconds, bytes: result.bytes))
            }
            await audit.releaseClipReservation(reservation)
            return .clip(.init(phase: .discarded, reason: "auditFailure",
                               durationMS: result.milliseconds, bytes: result.bytes))
        }
        if outcome.saved, let staged { ClipPublicationReceipt.clear(from: staged.descriptor) }
        return .clip(report)
    }

    private func publishClip(
        _ staged: OwnerClipFile.Staged, result: OwnerClip.Result, reservation: UUID
    ) async -> OwnerClip.Result {
        let intent = AuditEvent.ownerClip(.publishing, durationMS: result.milliseconds,
                                          bytes: result.bytes, reason: "ready")
        do {
            let record = try await audit.recordClipPublishing(intent, reservation: reservation)
            let receipt = ClipPublicationReceipt(id: reservation, day: String(record.at.prefix(10)))
            try receipt.write(to: staged.descriptor)
        } catch {
            staged.discard()
            return .init(reason: "auditFailure", milliseconds: result.milliseconds, bytes: result.bytes)
        }
        do {
            try staged.publish()
            return result
        } catch {
            staged.discard()
            return result.fileFailure(error)
        }
    }

    private static func terminalClipReport(_ result: OwnerClip.Result) -> LocalOwnerClipReport {
        .init(phase: result.saved ? .ended : .discarded, reason: result.reason,
              durationMS: result.milliseconds, bytes: result.bytes)
    }

    func refuseOwnerClip(_ reason: String, client: LocalReplyConnection) async {
        let report = LocalOwnerClipReport(phase: .refused, reason: reason, durationMS: 0, bytes: 0)
        _ = await appendClipAudit(report)
        await respond(.clip(report), to: client)
    }

    private func appendClipAudit(_ report: LocalOwnerClipReport) async -> Bool {
        (try? await audit.record(report.auditEvent)) != nil
    }
}

extension LocalReplyEndpoint {
    /// Start recovery on the daemon's shared audit writer as soon as it is created. Listener startup runs
    /// independently, and clip admission stays closed until this job succeeds.
    public static func withOwnerClipRecovery(
        home: URL, log: @escaping @Sendable (WebSocketListenerEvent) -> Void,
        run: @Sendable () async throws -> Void
    ) async rethrows {
        try await AuditLog.$startOwnerClipRecovery.withValue({ audit in
            Task.detached(priority: .utility) {
                do {
                    try await recoverOwnerClips(home: home, audit: audit)
                    audit.clipRecovery.withLock { $0 = .ready }
                } catch {
                    audit.clipRecovery.withLock { $0 = .failed }
                    let reason = (error as? OwnerClipFile.Failure)?.rawValue ?? "reconciliationFailed"
                    log(.init(event: "clip_recovery_failed", detail: reason))
                }
            }
        }, operation: run)
    }

    public static func recoverOwnerClips(home: URL, audit: AuditLog) async throws {
        let recovered = try await audit.reconcileOwnerClips {
            try OwnerClipFile.recoverInterruptedStages(home: home)
            return try collectClipPublications(home: home)
        }
        if !recovered.isEmpty { try clearRecoveredPublications(recovered, home: home) }
    }

    private static func collectClipPublications(home: URL) throws -> [UUID: String] {
        let directory = try OwnerClipFile.openDirectory(home: home, create: false, allowMissing: true)
        guard directory >= 0 else { return [:] }
        defer { close(directory) }
        var publications: [UUID: String] = [:]
        try OwnerClipFile.forEachEntry(in: directory) { name in
            try ClipPublicationReceipt.withWAV(name: name, in: directory) { fd in
                guard let receipt = try ClipPublicationReceipt.read(from: fd) else { return }
                if let day = publications.updateValue(receipt.day, forKey: receipt.id), day != receipt.day {
                    throw OwnerClipFile.Failure.writeFailed
                }
            }
        }
        if !publications.isEmpty, fsync(directory) != 0 { throw OwnerClipFile.Failure.writeFailed }
        return publications
    }

    private static func clearRecoveredPublications(_ recovered: [UUID: String], home: URL) throws {
        let directory = try OwnerClipFile.openDirectory(home: home, create: false, allowMissing: true)
        guard directory >= 0 else { return }
        defer { close(directory) }
        try OwnerClipFile.forEachEntry(in: directory) { name in
            try ClipPublicationReceipt.withWAV(name: name, in: directory) { fd in
                guard let receipt = try ClipPublicationReceipt.read(from: fd), recovered[receipt.id] == receipt.day
                else { return }
                ClipPublicationReceipt.clear(from: fd)
            }
        }
    }
}

/// This survives the exclusive rename with the WAV inode. It contains only the opaque audit id and UTC day.
private struct ClipPublicationReceipt {
    private static let attribute = "com.mickdarling.hailing-station.pending-clip-audit"
    let id: UUID
    let day: String

    func write(to fd: Int32) throws {
        let bytes = Array((day + id.uuidString).utf8)
        let result = bytes.withUnsafeBytes {
            fsetxattr(fd, Self.attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }
        guard result == 0, fsync(fd) == 0 else { throw OwnerClipFile.Failure.writeFailed }
    }

    static func read(from fd: Int32) throws -> Self? {
        var bytes = [UInt8](repeating: 0, count: 46)
        let count = bytes.withUnsafeMutableBytes {
            fgetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0)
        }
        if count == -1, errno == ENOATTR { return nil }
        guard count == bytes.count, let day = String(bytes: bytes.prefix(10), encoding: .ascii),
              AuditChain.dayHasShape(day), let uuid = String(bytes: bytes.suffix(36), encoding: .ascii),
              let id = UUID(uuidString: uuid), uuid == id.uuidString else { throw OwnerClipFile.Failure.writeFailed }
        return Self(id: id, day: day)
    }

    static func clear(from fd: Int32) {
        // An already durable terminal record is idempotent if the marker survives cleanup.
        _ = fremovexattr(fd, attribute, 0)
    }

    static func withWAV(name: String, in directory: Int32, _ use: (Int32) throws -> Void) throws {
        guard name.hasSuffix(".wav"),
              OwnerClipFile.valid(name) || OwnerClipFile.valid(String(name.dropLast(4))) else { return }
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw OwnerClipFile.Failure.unsafeDirectory
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw OwnerClipFile.Failure.unsafeDirectory }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, info.st_dev == opened.st_dev, info.st_ino == opened.st_ino else {
            throw OwnerClipFile.Failure.unsafeDirectory
        }
        try use(fd)
    }
}
#endif
