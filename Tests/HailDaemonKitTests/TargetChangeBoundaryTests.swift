import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct TargetChangeBoundaryTests {
    @Test func exactOwnerVectorStillCannotInsertShellOrTmuxSyntax() {
        let process = RotationProcess(trustedBinary: { _ in true })
        var grant = TargetPolicy(tier: .open, binding: "$1@1/%1:42")
        let agent = "/opt/agents/agy"
        let invalid = [["/bin/sh", "-c", "true"], ["agy"], [agent, ";"], [agent, "$(id)"],
                       [agent, "a'b"], [agent, "#{pane_pid}"], [agent, "a\nb"], [agent, "a b"]]
        grant.allowedRotationCommands = invalid + [[agent, "--resume"]]
        for command in invalid { #expect(!process.permits(command, grant: grant)) }
        #expect(!process.permits([agent], grant: grant))
        #expect(process.permits([agent, "--resume"], grant: grant))
    }

    @Test func malformedDelegationsFailClosedAndLegacyGrantsStayMinimal() throws {
        let base = #""tier":"open","binding":"$1@1/%1:42","capture":false"#
        for field in [#""recoveryPeers":null"#, #""allowedRotationCommands":["agy"]"#, #""recoveryPeers":true"#] {
            let bytes = Data("{\(base),\(field)}".utf8)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(TargetPolicy.self, from: bytes) }
        }
        let legacy = try JSONDecoder().decode(TargetPolicy.self, from: Data("{\(base)}".utf8))
        #expect(legacy.allowedRotationCommands.isEmpty && legacy.recoveryPeers.isEmpty)
        let data = try Policy.encoder().encode(legacy)
        let encoded = try #require(String(bytes: data, encoding: .utf8))
        #expect(!encoded.contains("recoveryPeers") && !encoded.contains("allowedRotationCommands"))
    }

    @Test func replacementKeepsOtherWritersOutThroughCommitAndReload() async throws {
        let file = PolicyFile(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("locked-\(UUID())", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: file.directory) }
        let id = "tmux:work"
        let old = "$1@20/%3:100"
        let new = "$1@20/%3:101"
        try file.save(Policy(targets: [id: TargetPolicy(tier: .open, binding: old)]))
        let contender: @Sendable () throws -> Void = {
            _ = try file.update(synchronizeDirectory: { _ in 0 }, waitBetweenAttempts: { _ in }, { $0.deny(id) })
        }
        let busy = PolicyFileError.busy(file.directory.path)
        try await file.replaceBinding(for: id) { policy in
            #expect(policy.targets[id]?.binding == old)
            #expect(throws: busy) { try contender() }
            return new
        } didCommit: { update in
            let persisted = try file.load()
            #expect(persisted == update.policy)
            #expect(update.policy.targets[id]?.binding == new)
            #expect(throws: busy) { try contender() }
        }
        try contender()
        #expect(try file.load().targets[id] == nil)
    }
}
