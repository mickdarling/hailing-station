#if os(macOS)
import Darwin
import Foundation

enum TargetChangeError: Error {
    case invalidRequest, notOpen, bindingMismatch, untrustedExecutable, unauthorizedPeer, policyUnavailable
    case committedButAuditFailed, committedButReloadFailed, committedButSyncFailed
}

/// Local only. No WebSocket, transcript or remote approval path can construct a request here.
struct TargetChange: Sendable {
    let target: String
    let command: [String]
    let peer: String?
    let caller: pid_t
    var process = RotationProcess()

    init(arguments: [String], caller: pid_t) throws {
        guard arguments.count >= 4, arguments[1].hasPrefix("tmux:") else { throw TargetChangeError.invalidRequest }
        target = arguments[1]
        self.caller = caller
        switch (arguments[0], arguments[2]) {
        case ("rotate", "--"):
            command = Array(arguments.dropFirst(3))
            peer = nil
        case ("rebind", "--peer") where arguments.count == 4:
            peer = arguments[3]
            command = []
        default: throw TargetChangeError.invalidRequest
        }
    }

    func apply(host: HailHost, file: PolicyFile, audit: AuditLog) async throws {
        guard let (adapter, _) = try? await host.registry.resolve(target), let terminal = adapter as? TmuxAdapter,
              let expected = await host.refreshedPolicy()?.targets[target], expected.tier == .open else {
            throw TargetChangeError.notOpen
        }
        do {
            try await file.replaceBinding(for: target) { policy in
                guard policy.targets[self.target] == expected, await !host.lockdown.isOn else {
                    throw TargetChangeError.policyUnavailable
                }
                return try await verifiedBinding(in: policy, terminal: terminal, audit: audit, host: host)
            } didCommit: { update in
                try await finish(update, previous: expected.binding, host: host, audit: audit)
            }
        } catch {
            _ = await host.refreshedPolicy()
            throw error
        }
    }

    private func finish(_ update: PolicyUpdate, previous: String, host: HailHost, audit: AuditLog) async throws {
        let current = await host.refreshedPolicy()
        guard let grant = update.policy.targets[target] else { throw TargetChangeError.committedButReloadFailed }
        let event: AuditEvent = if let peer {
            .targetReboundPeer(target: target, previous: previous, binding: grant.binding, peer: peer)
        } else {
            .targetRotated(target: target, previous: previous, binding: grant.binding)
        }
        do { try await audit.record(event) } catch { throw TargetChangeError.committedButAuditFailed }
        guard current?.targets[target] == grant else { throw TargetChangeError.committedButReloadFailed }
        if update.durabilityFailure != nil { throw TargetChangeError.committedButSyncFailed }
    }

    private func verifiedBinding(
        in policy: Policy, terminal: TmuxAdapter, audit: AuditLog, host: HailHost
    ) async throws -> String {
        let initial = try await terminal.rotationSessions()
        guard let live = initial[target], let grant = policy.targets[target],
              let pid = live.rotationPID else { throw TargetChangeError.bindingMismatch }
        if let peer {
            try verifyPeer(peer, in: initial, policy: policy, grant: grant)
            try verifyReplacement(live, against: grant)
        } else {
            guard live.binding == grant.binding, process.isAgent(pid) else {
                throw TargetChangeError.bindingMismatch
            }
            guard process.permits(command, grant: grant) else { throw TargetChangeError.untrustedExecutable }
        }
        // Fail closed on an unavailable audit writer before destroying a pane or granting a binding.
        try await audit.record(.targetChangeAuthorized(target: target, previous: grant.binding, actor: peer ?? "local"))
        guard await !host.lockdown.isOn else { throw TargetChangeError.policyUnavailable }
        host.targetPolicy.retire(target)
        let expected: String
        if peer == nil {
            guard process.isAgent(pid), process.permits(command, grant: grant) else {
                throw TargetChangeError.untrustedExecutable
            }
            expected = try await terminal.rotate(live, command: command, process: process)
        } else {
            expected = live.binding
        }
        let final = try await terminal.rotationSessions()
        guard let replacement = final[target], replacement.binding == expected,
              await !host.lockdown.isOn else { throw TargetChangeError.bindingMismatch }
        if let peer { try verifyPeer(peer, in: final, policy: policy, grant: grant) }
        try verifyReplacement(replacement, against: grant)
        return replacement.binding
    }

    private func verifyReplacement(_ live: TmuxAdapter.Session, against grant: TargetPolicy) throws {
        guard live.replacesOnlyPID(of: grant.binding), let pid = live.rotationPID else {
            throw TargetChangeError.bindingMismatch
        }
        guard let path = process.executable(pid),
              (peer == nil ? [command] : grant.allowedRotationCommands).contains(where: {
                  $0.first == path && process.permits($0, grant: grant)
              }) else { throw TargetChangeError.untrustedExecutable }
    }

    private func verifyPeer(
        _ peer: String, in sessions: [String: TmuxAdapter.Session], policy: Policy, grant: TargetPolicy
    ) throws {
        guard peer != target, grant.recoveryPeers.contains(peer),
              let allowed = policy.targets[peer], allowed.tier != .locked,
              let live = sessions[peer], live.binding == allowed.binding, let pid = live.rotationPID,
              live.paneID != sessions[target]?.paneID, process.isAgent(pid),
              process.descendsFrom(caller, pid) else { throw TargetChangeError.unauthorizedPeer }
    }
}
#endif
