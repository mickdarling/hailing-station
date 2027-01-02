import Foundation
import Testing
@testable import HailDaemonKit

/// No real tmux or policy. The runner models the server returning a PID synchronously at respawn.
private actor RotationRunner: CommandRunner {
    var live = "$1|20|%3|100|work", peer = "0|$2|21|%4|200|peer", after = "$1|20|%3|101|work"
    var actions: [[String]] = []
    private var beforeRespawn: (@Sendable () async -> Void)?

    func set(live: String? = nil, peer: String? = nil, after: String? = nil,
             beforeRespawn: (@Sendable () async -> Void)? = nil) {
        self.beforeRespawn = beforeRespawn
        if let live { self.live = live }
        if let peer { self.peer = peer }
        if let after { self.after = after }
    }

    func run(_ executable: String, _ arguments: [String]) async throws -> CommandResult {
        if arguments.first == "list-sessions" {
            if arguments.last == TmuxAdapter.listFormat { return .init(exitCode: 0, stdout: live) }
            return .init(exitCode: 0, stdout: "0|\(live)\n\(peer)\n")
        }
        actions.append(arguments)
        await beforeRespawn?()
        live = after
        return .init(exitCode: 0, stdout: "$1@20/%3:101\n")
    }
}

@Suite struct TargetChangeTests {
    private let runner = RotationRunner()
    private let file = PolicyFile(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("change-\(UUID())", isDirectory: true))
    private var audit: AuditLog { AuditLog(directory: file.directory.appendingPathComponent("audit")) }
    private let command = ["/opt/agents/agy", "--resume"]
    private let target = "tmux:work", peer = "tmux:peer"
    private let old = "$1@20/%3:100", new = "$1@20/%3:101"

    private func cleanup() { try? FileManager.default.removeItem(at: file.directory) }

    private func setup(tier: Tier = .open) async throws -> HailHost {
        var policy = Policy(deliveriesPerMinute: 17)
        try policy.allow(target, binding: old, tier: tier, capture: true)
        try policy.allow(peer, binding: "$2@21/%4:200", tier: .open)
        policy.targets[target]?.allowedRotationCommands = [command]
        policy.targets[target]?.recoveryPeers = [peer]
        try file.save(policy)
        let registry = Registry()
        try await registry.register(TmuxAdapter(runner: runner, pollInterval: nil))
        return try HailHost(registry: registry, store: file)
    }

    private func change(_ args: [String], caller: Int32 = 300) throws -> TargetChange {
        var change = try TargetChange(arguments: args, caller: caller)
        change.process = RotationProcess(
            trustedBinary: { $0 == "/opt/agents/agy" },
            executable: { _ in "/opt/agents/agy" },
            descendsFrom: { $0 == 300 && $1 == 200 }
        )
        return change
    }

    private var rotate: [String] { ["rotate", target, "--"] + command }
    private var rebind: [String] { ["rebind", target, "--peer", peer] }

    @Test(arguments: [false, true])
    func successfulChangeRefreshesMemoryRetiresOldGrantAndVerifiesAudit(recover: Bool) async throws {
        defer { cleanup() }
        let host = try await setup()
        var expected = try file.load()
        expected.targets[target]?.binding = new
        let generation = await host.inputPolicyGeneration(for: target)
        if recover { await runner.set(live: "$1|20|%3|101|work") }
        let log = audit
        try await change(recover ? rebind : rotate).apply(host: host, file: file, audit: log)
        #expect(try file.load() == expected)
        #expect(await host.currentPolicy == expected)
        #expect(throws: HostError.self) { try generation.requireCurrent() }
        let actions = await runner.actions
        if recover {
            #expect(actions.isEmpty)
        } else {
            let action = try #require(actions.first)
            #expect(actions.count == 1)
            #expect(action.prefix(4) == ["if-shell", "-F", "-t", "$1:"])
            #expect(action[4].contains(old) && action[4].contains("pane_dead"))
            #expect(action[5].contains("respawn-pane -k -t %3 'exec /opt/agents/agy --resume'"))
        }
        let history = AuditHistory(directory: await log.directory)
        #expect(try history.verify().records == 3)
        let lines = try history.tail()
        let last = try #require(lines.last)
        let record = try JSONDecoder().decode(AuditRecord.self, from: Data(last.utf8))
        #expect(record.kind == (recover ? "target_rebound_peer" : "target_rotated"))
        #expect(record.fields["previous"] == .string(old))
        #expect(record.fields["binding"] == .string(new))
        if recover { #expect(record.fields["peer"] == .string(peer)) }
        #expect(!last.contains("resume"))
        let altered = lines.dropLast() + [last.replacingOccurrences(of: ":101", with: ":999")]
        #expect(throws: AuditVerifyError.self) { try AuditChain.verify(lines: Array(altered)) }
    }

    @Test(arguments: ["rebound", "missing", "locked", "confirm", "path", "argv", "shell", "audit"])
    func refusesBeforeRespawn(_ reason: String) async throws {
        defer { cleanup() }
        let host = try await setup(tier: Tier(rawValue: reason) ?? .open)
        var request = try change(rotate)
        let log = audit
        switch reason {
        case "rebound": await runner.set(live: "$1|20|%3|101|work")
        case "missing": _ = try await host.deny(target)
        case "path": request = try change(["rotate", target, "--", "/other/agy"])
        case "argv": request = try change(rotate + ["--extra"])
        case "shell": request.process.executable = { _ in "/bin/zsh" }
        case "audit": await log.setSynchronizeForTesting { _ in -1 }
        default: break
        }
        let before = try file.load()
        await #expect(throws: (any Error).self) { try await request.apply(host: host, file: file, audit: log) }
        #expect(await runner.actions.isEmpty)
        #expect(try file.load() == before)
    }

    @Test(arguments: ["session", "creation", "pane", "unchanged", "shell", "spoof", "dead", "rebound",
                      "unlisted", "locked", "self", "wrongPath", "untrusted"])
    func peerRecoveryRefusesUnverifiedTransitions(_ reason: String) async throws {
        defer { cleanup() }
        let host = try await setup()
        let replacements = ["session": "$9|20|%3|101|work", "creation": "$1|99|%3|101|work",
                            "pane": "$1|20|%9|101|work", "unchanged": "$1|20|%3|100|work"]
        await runner.set(live: replacements[reason] ?? "$1|20|%3|101|work")
        var request = try change(rebind, caller: reason == "spoof" ? 301 : 300)
        switch reason {
        case "shell": request.process.executable = { $0 == 101 ? "/bin/sh" : "/opt/agents/agy" }
        case "wrongPath": request.process.executable = { $0 == 101 ? "/other/agy" : "/opt/agents/agy" }
        case "untrusted": request.process.trustedBinary = { _ in false }
        case "dead": await runner.set(peer: "1|$2|21|%4|200|peer")
        case "rebound": await runner.set(peer: "0|$2|21|%4|201|peer")
        case "locked": _ = try await host.setTier(.locked, for: peer)
        case "self": request = try change(["rebind", target, "--peer", target])
        case "unlisted": _ = try file.update { $0.targets[target]?.recoveryPeers = [] }
        default: break
        }
        await #expect(throws: TargetChangeError.self) { try await request.apply(host: host, file: file, audit: audit) }
        #expect(try file.load().targets[target]?.binding == old)
        #expect(await host.currentPolicy.targets[target]?.binding == old)
        #expect(await runner.actions.isEmpty)
    }

    @Test func postRespawnPIDSubstitutionCannotBeAdopted() async throws {
        defer { cleanup() }
        let host = try await setup()
        await runner.set(after: "$1|20|%3|102|work")
        await #expect(throws: TargetChangeError.bindingMismatch) {
            try await change(rotate).apply(host: host, file: file, audit: audit)
        }
        #expect(await runner.actions.count == 1)
        #expect(try file.load().targets[target]?.binding == old)
    }

    @Test func ownerAllowReloadsRunningHostWithoutRestart() async throws {
        defer { cleanup() }
        let host = try await setup()
        let other = try HailHost(registry: await host.registry, store: file)
        await runner.set(live: "$1|20|%3|101|work")
        _ = try await other.allow(target, tier: .open)
        #expect(await host.currentPolicy.targets[target]?.binding == old)
        let response = await LocalTargetControl.handle(["reload"], caller: 123, host: host, file: file, audit: audit)
        #expect(response.delivered == 1)
        #expect(await host.currentPolicy.targets[target]?.binding == new)
        #expect(await host.currentPolicy.targets[target]?.recoveryPeers == [peer])
    }
}

extension TargetChangeTests {
    @Test(arguments: [false, true])
    func refreshDuringRotationKeepsOnlyTheChangingTargetRetired(rollback: Bool) async throws {
        defer { cleanup() }
        let host = try await setup()
        let prior = await host.inputPolicyGeneration(for: target)
        let other = await host.inputPolicyGeneration(for: peer)
        await runner.set(after: rollback ? "$1|20|%3|102|work" : nil) {
            #expect(await host.refreshedPolicy() != nil)
            let fresh = await host.inputPolicyGeneration(for: target)
            #expect(throws: HostError.self) { try fresh.requireCurrent() }
            let unchanged = await host.inputPolicyGeneration(for: peer)
            #expect(other.isSameGeneration(as: unchanged))
        }
        do {
            try await change(rotate).apply(host: host, file: file, audit: audit)
        } catch TargetChangeError.bindingMismatch where rollback {}
        await runner.set()
        #expect(await runner.actions.count == 1)
        let restored = await host.inputPolicyGeneration(for: target)
        try restored.requireCurrent()
        #expect(restored.binding == (rollback ? old : new))
        #expect(throws: HostError.self) { try prior.requireCurrent() }
    }
}
