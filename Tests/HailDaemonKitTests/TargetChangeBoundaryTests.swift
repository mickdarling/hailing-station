import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct TargetChangeBoundaryTests {
    @Test func controlCreatesPrivatePolicyDirectoryOnFirstStart() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PolicyFile(directory: directory)
        let host = try HailHost(registry: Registry(), store: file)
        let audit = AuditLog(directory: directory.appendingPathComponent("audit"))
        #expect(try PolicyFile.info(directory) == nil)
        let control = try LocalTargetControl.start(host: host, file: file, audit: audit)
        defer { control.cancel() }
        let info = try #require(try PolicyFile.info(directory))
        #expect(info.st_uid == getuid())
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(try PolicyFile.info(file.path) == nil)
        let socket = LocalTargetControl.socketURL(directory: directory, pid: getpid())
        let created = try #require(try PolicyFile.info(socket))
        #expect(created.st_mode & S_IFMT == S_IFSOCK)
        control.cancel()
        #expect(try PolicyFile.info(socket) == nil)
    }

    @Test func controlPreparesPrivateDirectoryBeforeCheckingSocketLength() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hc-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = PolicyFile(directory: root.appendingPathComponent(String(repeating: "a", count: 104)))
        let host = try HailHost(registry: Registry(), store: file)
        let audit = AuditLog(directory: root.appendingPathComponent("audit"))
        #expect(throws: LocalReplyEndpointError.invalidSocketPath) {
            try LocalTargetControl.start(host: host, file: file, audit: audit).cancel()
        }
        let info = try #require(try PolicyFile.info(file.directory))
        #expect(info.st_uid == getuid())
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(try PolicyFile.info(file.path) == nil)
    }

    @Test func controlRejectsSymlinkAndWritableAncestor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hc-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try PolicyFile(directory: root).createDirectoryIfMissing()
        let file = PolicyFile(directory: root.appendingPathComponent("config"))
        let host = try HailHost(registry: Registry(), store: file)
        let audit = AuditLog(directory: root.appendingPathComponent("audit"))
        try FileManager.default.createSymbolicLink(at: file.directory, withDestinationURL: root)
        #expect(throws: PolicyFileError.self) {
            try LocalTargetControl.start(host: host, file: file, audit: audit).cancel()
        }
        try FileManager.default.removeItem(at: file.directory)
        try #require(chmod(root.path, 0o777) == 0)
        let resolved = try LocalReplyEndpoint.resolvedDirectory(root)
        #expect(throws: LocalReplyEndpointError.failed("socket path has an unsafe ancestor: \(resolved.path)")) {
            try LocalTargetControl.start(host: host, file: file, audit: audit).cancel()
        }
    }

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
