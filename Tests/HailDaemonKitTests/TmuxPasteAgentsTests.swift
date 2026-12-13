import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct TmuxPasteAgentsTests {
    @Test func defaultsAreExactNames() throws {
        let fixture = try PasteAgentDirectory()
        defer { fixture.remove() }
        let agents = TmuxPasteAgents(policy: fixture.policy)
        for name in ["claude", "claude.exe", "codex", "agy", "antigravity", "antigravity-cli", "opencode"] {
            #expect(agents.contains(name))
        }
        for name in ["not-agy", "agy-cli", "opencode2", "node", "python3", "cat", "zsh", ""] {
            #expect(!agents.contains(name))
        }
    }

    @Test func reloadAddsAndRevokesWithoutRetainingStaleGrants() throws {
        let fixture = try PasteAgentDirectory()
        defer { fixture.remove() }
        let name = "qa.Agent_2-x"
        func allowed() -> Bool { TmuxPasteAgents(policy: fixture.policy).contains(name) }
        #expect(!allowed())
        try fixture.write([name])
        #expect(allowed())
        try fixture.write([])
        #expect(!allowed())
        try fixture.write([name])
        #expect(allowed())
        try Data("[".utf8).write(to: fixture.file)
        #expect(!allowed())
        try fixture.write([name])
        try FileManager.default.removeItem(at: fixture.file)
        #expect(!allowed())
    }

    @Test func rawShellsAndUnsafeNamesRejectTheEntireList() throws {
        let fixture = try PasteAgentDirectory()
        defer { fixture.remove() }
        let shells = ["sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "dash", "login", "mksh", "ash", "pwsh"]
        let unsafe = ["", " ", ".", "..", "x y", "-x", "a/b", "x\n", "x;y", "x|y", "x,y", "x'\"", "x\u{60}id\u{60}",
                      "#{pane_pid}", "x$(id)", "a\\b", "[x]", "a*", "a+b", "a&b", "x>", "é", "K", "node",
                      "python3", "env", "0123456789abcdef"]
        for name in shells.flatMap({ [$0, "-" + $0, $0.uppercased(), $0 + ".exe"] }) + unsafe {
            #expect(!TmuxPasteAgents.valid(name))
            try fixture.write(["custom", name])
            let agents = TmuxPasteAgents(policy: fixture.policy)
            #expect(!agents.contains(name))
            #expect(!agents.contains("custom"))
            #expect(agents.contains("agy"))
        }
    }

    @Test func onlySimpleForegroundInvocationsMatchTheObservedReader() {
        func matches(_ script: String) -> Bool {
            TmuxPasteWrapper.directLaunch(script, shell: "zsh", agent: "agy")
        }
        #expect(matches("agy --resume synthetic-id; exec zsh"))
        #expect(matches("/usr/local/bin/agy --flag=value; exec /bin/zsh"))
        #expect(matches("agy"))
        for script in [#"eval "$1""#, "source launch", ". launch", "other agy", "not-agy", "agy & read line",
                       "agy; read line", "agy; exec bash", "agy; exec zsh; read line", "agy $(read line)",
                       "agy | cat", "agy < /dev/tty", "agy\nread line", "agy;"] {
            #expect(!matches(script), "\(script)")
        }
    }

    @Test func insecureFilesAndDirectoriesNeverContributeNames() throws {
        let fixture = try PasteAgentDirectory()
        defer { fixture.remove() }
        func allowed() -> Bool { TmuxPasteAgents(policy: fixture.policy).contains("custom") }
        try fixture.write(["custom"])
        #expect(allowed())
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.file.path)
        #expect(!allowed())
        try fixture.write(["custom"])
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.policy.directory.path)
        #expect(!allowed())
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.policy.directory.path)
        let target = fixture.policy.directory.appendingPathComponent("other")
        try manager.moveItem(at: fixture.file, to: target)
        try manager.createSymbolicLink(at: fixture.file, withDestinationURL: target)
        #expect(!allowed())
        try manager.removeItem(at: fixture.file)
        try fixture.write(Array(repeating: "custom", count: 1024))
        #expect(!allowed())
    }
}

struct PasteAgentDirectory {
    let policy: PolicyFile
    var file: URL { policy.directory.appendingPathComponent(TmuxPasteAgents.fileName) }

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paste-agents-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        policy = PolicyFile(directory: directory)
    }

    func write(_ commands: [String]) throws {
        try JSONEncoder().encode(commands).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func remove() { try? FileManager.default.removeItem(at: policy.directory) }
}
