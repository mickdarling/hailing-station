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

    @Test func backgroundAgentCannotQualifyTheShellReadingInput() async throws {
        let script = #""$1" <&0 & read line; wait"#
        try await withWrapper("agy", script: script) { adapter, pane, _ in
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
                try await adapter.capture(pane.name).contains("returned-to-shell")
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
        _ name: String, script: String = #""$1"; echo returned-to-shell; exec /bin/zsh -f"#,
        exercise: (TmuxAdapter, TmuxAdapter.Session, PasteAgentDirectory) async throws -> Void
    ) async throws {
        let fixture = try PasteAgentDirectory()
        defer { fixture.remove() }
        let socket = "hail-wrapper-\(UUID())"
        let runner = ProcessCommandRunner()
        let path = try await TmuxPasteEchoFixture.compile(name, in: fixture.policy.directory, runner: runner)
        let created = try await runner.run("tmux", [
            "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "target", "-x", "200", "-y", "50",
            "/usr/bin/env", "ZDOTDIR=\(fixture.policy.directory.path)", "/bin/zsh", "-c", script, "zsh", path
        ])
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
