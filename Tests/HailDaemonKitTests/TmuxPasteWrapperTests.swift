import Foundation
import Testing
@testable import HailDaemonKit

/// A private real tmux server. The zsh -c parent and its single child share the foreground group on macOS.
@Suite(.enabled(if: TmuxProbe.available), .serialized, .timeLimit(.minutes(1)))
struct TmuxPasteWrapperTests {
    @Test(arguments: ["agy", "opencode", "antigravity", "antigravity-cli", "claude", "claude.exe", "codex"])
    func foregroundReaderGetsOneFramedPasteAndEnter(_ name: String) async throws {
        try await withWrapper(name) { adapter, pane, _ in
            let framed = try PastedContent.frame(spoken: "describe", pasted: "a'; $(touch PWNED)\nsecond line")
            let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
            try await adapter.deliver(framed, to: pane.name, binding: pane.binding, authority: authority)
            let marker = String(framed.prefix { !$0.isWhitespace })
            #expect(try await TmuxPasteAgentTests().eventually {
                let screen = try await adapter.capture(pane.name)
                return PastedContentTests.occurrences(of: marker, in: screen) == 2
            })
        }
    }

    @Test func ownerCanRegisterAndRevokeTheLiveReader() async throws {
        try await withWrapper("custom.1") { adapter, pane, fixture in
            func reader() -> TmuxPasteWrapper? {
                TmuxPasteWrapper(panePID: pane.panePID, policy: fixture.policy)
            }
            #expect(reader() == nil)
            try fixture.write(["custom.1"])
            let grant = try #require(reader())
            try grant.recheck()
            let check = grant.guarded("display-message -p allowed", pane: pane.paneID,
                                      refusal: "display-message -p refused")
            let result = try await adapter.tmux(check, failure: AdapterError.deliveryFailed)
            #expect(result.stdout.hasPrefix("allowed"))
            try fixture.write(["custom.1", "bash"])
            #expect(reader() == nil)
            #expect(throws: AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)) { try grant.recheck() }
            try fixture.write([])
            #expect(reader() == nil)
        }
    }

    @Test(arguments: ["unlisted", "node", "zsh"])
    func unknownReaderOrShellDoesNotQualify(_ name: String) async throws {
        try await withWrapper(name) { adapter, pane, _ in
            let before = await adapter.observePane(pane.paneID)
            let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
            let frame = try PastedContent.frame(spoken: "", pasted: "synthetic data")
            await #expect(throws: AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)) {
                try await adapter.deliver(frame, to: pane.name, binding: pane.binding, authority: authority)
            }
            #expect(await adapter.observePane(pane.paneID) == before)
        }
    }

    @Test(arguments: [false, true])
    func backgroundAgentCannotQualifyTheShellReadingInput(indirect: Bool) async throws {
        // Preserve the tty before zsh assigns /dev/null to stdin for an asynchronous command.
        let background = "exec 3<&0; agy <&3 & read line; wait"
        let launch = indirect ? [#"eval "$1""#, "zsh", background] : [background]
        try await withWrapper("agy", launch: launch) { adapter, pane, _ in
            #expect(TmuxPasteWrapper(panePID: pane.panePID) == nil)
            let before = await adapter.observePane(pane.paneID)
            let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
            let frame = try PastedContent.frame(spoken: "", pasted: "synthetic data")
            await #expect(throws: AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)) {
                try await adapter.deliver(frame, to: pane.name, binding: pane.binding, authority: authority)
            }
            #expect(await adapter.observePane(pane.paneID) == before)
        }
    }

    @Test func rawShellFormatAlsoDeniesLoginCaseVariantsAndUnknownCommand() async throws {
        try await TmuxPasteAgentTests().withPane("cat") { adapter, pane in
            for command in ["login", "-login", "ZSH", "BASH.exe", "pwsh", "ash", ""] {
                let format = TmuxSubmissionTicket.isRawShellFormat
                    .replacingOccurrences(of: "#{pane_current_command}", with: command)
                let result = try await adapter.tmux(["display-message", "-p", "-t", pane.paneID, format],
                                                    failure: AdapterError.deliveryFailed)
                #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1", "\(command)")
            }
        }
    }

    @Test func shellAfterChildExitGetsNeitherEnterNorAStaleServerWrite() async throws {
        try await withWrapper("agy") { adapter, pane, _ in
            let grant = try #require(TmuxPasteWrapper(panePID: pane.panePID))
            let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
            let control = TmuxDeliveryControl(target: pane.name, authority: authority)
            let frame = try PastedContent.frame(spoken: "", pasted: "synthetic data")
            _ = try await adapter.paste(frame, into: pane, control: control) {}
            // Send EOF to the synthetic reader on this socket. The same pane PID then execs an interactive zsh.
            try await adapter.tmux(["send-keys", "-t", pane.paneID, "C-d", "C-d"], failure: AdapterError.deliveryFailed)
            try #require(try await TmuxPasteAgentTests().eventually {
                let shell = try await adapter.runner.run("/bin/ps", ["-p", pane.panePID, "-o", "command="])
                return ["zsh", "/bin/zsh"].contains(shell.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            })
            let before = await adapter.observePane(pane.paneID)
            await #expect(throws: AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)) {
                try await adapter.pressEnter(pane, control: control)
            }
            #expect(!control.didEnter)
            let stale = grant.guarded("display-message -p allowed", pane: pane.paneID,
                                      refusal: "display-message -p refused")
            let result = try await adapter.tmux(stale, failure: AdapterError.deliveryFailed)
            #expect(result.stdout.hasPrefix("refused"))
            #expect(await adapter.observePane(pane.paneID) == before)
        }
    }

    private func withWrapper(
        _ name: String, launch: [String]? = nil,
        exercise: (TmuxAdapter, TmuxAdapter.Session, PasteAgentDirectory) async throws -> Void
    ) async throws {
        let fixture = try PasteAgentDirectory()
        defer { fixture.remove() }
        let socket = "hail-wrapper-\(UUID())"
        let runner = ProcessCommandRunner()
        _ = try await TmuxPasteEchoFixture.compile(name, in: fixture.policy.directory, runner: runner)
        let directory = fixture.policy.directory.path
        let command = launch ?? ["\(name) --resume synthetic-id; exec /bin/zsh"]
        let created = try await runner.run("tmux", [
            "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "target", "-x", "200", "-y", "50",
            "/usr/bin/env", "ZDOTDIR=\(directory)", "PATH=\(directory):/usr/bin:/bin", "/bin/zsh", "-c"
        ] + command)
        try #require(created.exitCode == 0, "\(created.errorText)")
        var failure: (any Error)?
        do {
            let adapter = TmuxAdapter(runner: runner, socket: socket, pollInterval: nil)
            let pane = try await adapter.verified("target", binding: nil)
            try #require(try await TmuxPasteAgentTests().eventually {
                let result = try await adapter.tmux(["display-message", "-p", "-t", pane.paneID,
                                                     "#{pane_current_command}"], failure: AdapterError.deliveryFailed)
                let children = try await runner.run("/usr/bin/pgrep", ["-P", pane.panePID, "-x", name])
                return result.stdout.hasPrefix("zsh") && children.exitCode == 0
            })
            try await exercise(adapter, pane, fixture)
        } catch {
            failure = error
        }
        _ = try await runner.run("tmux", ["-L", socket, "kill-server"])
        try? FileManager.default.removeItem(atPath: "/tmp/tmux-\(getuid())/\(socket)")
        if let failure { throw failure }
    }
}

struct TmuxPasteProcArgsTests {
    private func buffer(_ argc: Int32, _ fields: String, path: String = "/bin/zsh") -> [UInt8] {
        withUnsafeBytes(of: argc) { Array($0) } + Array("\(path)\0\0\0\0\(fields)".utf8)
    }
    private func matches(_ bytes: [UInt8]) -> Bool {
        TmuxPasteWrapper.matchesProcArgs(bytes[...], shell: "zsh", agent: "agy")
    }

    @Test func paddedArgumentsEndBeforeEnvironment() {
        #expect(matches(buffer(3, "/opt/homebrew/bin/zsh\0-c\0agy; exec zsh\0KEY=value\0")))
        #expect(matches(buffer(3, "-zsh\0-c\0agy\0KEY=\(String(repeating: "x", count: 9000))\0")))
        #expect(!matches(buffer(4, "\0/tmp/other.sh\0-c\0agy\0")))
        #expect(!matches(buffer(1, "/opt/homebrew/bin/zsh\0-c\0agy\0")))
        #expect(!matches(buffer(3, "/bin/bash\0-c\0agy\0")))
        #expect(!matches(buffer(3, "zsh\0\0-c\0agy\0")))
        #expect(!matches(buffer(3, "zsh\0-c\0\0agy\0")))
    }

    @Test func malformedOrTruncatedArgumentsFailClosed() {
        let valid = "zsh\0-c\0agy\0"
        #expect(!matches(buffer(.max, valid)))
        #expect(!matches(buffer(3, valid, path: "")))
        #expect(!matches(buffer(3, "zsh\0-c\0agy") + [0xff, 0]))
        for length in 0..<buffer(3, valid).count {
            #expect(!matches(Array(buffer(3, valid).prefix(length))))
        }
    }

    @Test func liveShellArguments() async throws {
        let fixture = try PasteAgentDirectory()
        defer { fixture.remove() }
        let helper = try await TmuxPasteEchoFixture.compile("zsh", in: fixture.policy.directory, runner: .init())
        #expect(try inspect("/bin/zsh", ["/bin/zsh", "-c", "agy"]))
        #expect(try !inspect("/bin/zsh", ["", "/tmp/other.sh", "-c", "agy"]))
        #expect(try inspect(helper, [helper, "-c", "agy"], padding: 9000))
    }

    // Suspend at exec so argv is stable and none of the synthetic commands can run.
    private func inspect(_ path: String, _ arguments: [String], padding: Int = 0) throws -> Bool {
        var attributes: posix_spawnattr_t?
        try #require(posix_spawnattr_init(&attributes) == 0)
        defer { posix_spawnattr_destroy(&attributes) }
        try #require(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED)) == 0)
        var argv = arguments.map { strdup($0) } + [nil]
        var envp = [strdup("PAD=" + String(repeating: "x", count: padding)), nil]
        defer { argv.forEach { free($0) }; free(envp[0]) }
        var pid: pid_t = 0
        try #require(posix_spawn(&pid, path, nil, &attributes, &argv, &envp) == 0)
        defer { kill(pid, SIGKILL); waitpid(pid, nil, 0) }
        var query = [CTL_KERN, KERN_PROCARGS2, pid], needed = 0
        try #require(sysctl(&query, 3, nil, &needed, nil, 0) == 0 && needed > padding)
        return TmuxPasteWrapper.commandShell(pid, shell: "zsh", agent: "agy")
    }
}
