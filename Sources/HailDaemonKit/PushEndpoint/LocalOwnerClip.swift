import Foundation
import Network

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
        let start = LocalOwnerClipReport(phase: .started, reason: "owner", durationMS: clip.seconds * 1_000, bytes: 0)
        guard let reservation = try? await audit.beginOwnerClip(start.auditEvent) else {
            return .clip(.init(phase: .refused, reason: "auditFailure", durationMS: 0, bytes: 0))
        }
        guard await sendStart(.clip(start)) else {
            return await completeOwnerClip(.init(reason: "streamChanged", milliseconds: 0, bytes: 0),
                                           staged: nil, reservation: reservation)
        }
        do {
            try router.armOwnerClip(clip)
        } catch {
            let reason = (error as? OwnerClip.Failure) ?? .streamChanged
            return await completeOwnerClip(.init(reason: reason.rawValue, milliseconds: 0, bytes: 0),
                                           staged: nil, reservation: reservation)
        }
        // An armed clip's decision and cleanup outlive the requesting socket.
        let (result, staged) = await Task { await clip.stageResult() }.value
        return await completeOwnerClip(result, staged: staged, reservation: reservation)
    }

    private func completeOwnerClip(
        _ result: OwnerClip.Result, staged: OwnerClipFile.Staged?, reservation: UUID
    ) async -> LocalReplyResponse {
        let outcome = if let staged {
            await publishClip(staged, result: result, reservation: reservation)
        } else { result }
        let report = Self.terminalClipReport(outcome)
        // The reservation is consumed even when the terminal append encounters an I/O failure.
        _ = try? await audit.recordClipTerminal(report.auditEvent, reservation: reservation)
        return .clip(report)
    }

    private func publishClip(
        _ staged: OwnerClipFile.Staged, result: OwnerClip.Result, reservation: UUID
    ) async -> OwnerClip.Result {
        let intent = AuditEvent.ownerClip(.publishing, durationMS: result.milliseconds,
                                          bytes: result.bytes, reason: "ready")
        do {
            try await audit.recordClipPublishing(intent, reservation: reservation)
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
#endif
