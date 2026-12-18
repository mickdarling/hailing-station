import Foundation
import Testing
@testable import HailDaemonKit

/// #1603: real tmux and zsh, synthetic agents only. The command name stays zsh across the fallback exec.
extension TmuxPasteAgentTests {
    @Test(arguments: ["agy", "claude", "claude.exe", "codex"])
    func wrappedAgentTakesFramedPasteAndClearsOnlyItsDraft(_ agent: String) async throws {
        try await withAgent(agent, wrapped: true) { adapter, pane in
            try await self.exerciseAgent(adapter, pane: pane, wrapped: true)
        }
    }

    @Test func directAntigravityPromptUsesTheGreaterThanMarker() async throws {
        try await withAgent("agy", wrapped: false) { adapter, pane in
            try await self.exerciseAgent(adapter, pane: pane, wrapped: false)
        }
    }

    private func exerciseAgent(_ adapter: TmuxAdapter, pane: TmuxAdapter.Session, wrapped: Bool) async throws {
        var policy = Policy()
        try policy.allow("tmux:target", binding: pane.binding)
        #expect(await adapter.wrappedAgentCount(in: policy) == (wrapped ? 1 : 0))
        #expect(await adapter.wrappedAgentCount(in: Policy()) == 0)
        let draft = try await adapter.promptDraft("target", binding: pane.binding)
        #expect(draft.text == "abc")
        let flush = try await adapter.flushPrompt("target", binding: pane.binding, expecting: draft)
        #expect(flush.isEmpty && flush.clearedCharacters == 3)
        let frame = try PastedContent.frame(spoken: "summarise", pasted: "synthetic data")
        let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
        try await adapter.deliver(frame, to: "target", binding: pane.binding, authority: authority)
        #expect(try await eventually {
            let text = try await adapter.capture("target")
            return text.contains("synthetic data") && text.contains("submitted")
        })
    }

    @Test func fallbackShellRefusesAdmittedEnterNewPasteAndFlush() async throws {
        try await withAgent("agy", wrapped: true) { adapter, pane in
            let draft = try await adapter.promptDraft("target", binding: pane.binding)
            let frame = try PastedContent.frame(spoken: "", pasted: "synthetic data")
            let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
            let control = TmuxDeliveryControl(target: "target", authority: authority)
            _ = try await adapter.paste(frame, into: pane, control: control) {}
            try #require(try await self.eventually { try await adapter.capture("target").contains("synthetic data") })
            try await adapter.tmux(["send-keys", "-t", pane.paneID, "C-q"], failure: AdapterError.deliveryFailed)
            try #require(try await self.eventually { try await adapter.capture("target").contains("fallback>") })
            _ = try await adapter.verified("target", binding: pane.binding)
            let before = try #require(await adapter.observePane(pane.paneID))
            let refusal = AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)
            await #expect(throws: refusal) { try await adapter.pressEnter(pane, control: control) }
            #expect(!control.didEnter)
            await #expect(throws: refusal) {
                try await adapter.deliver(frame, to: "target", binding: pane.binding, authority: authority)
            }
            await #expect(throws: TmuxFlushRefusal.notAgent) {
                _ = try await adapter.flushPrompt("target", binding: pane.binding, expecting: draft)
            }
            #expect(await adapter.observePane(pane.paneID) == before)
        }
    }

    @Test func shellWithUnrecognizedChildRefusesBothOperations() async throws {
        try await withAgent("agy-helper", wrapped: true) { adapter, pane in
            let frame = try PastedContent.frame(spoken: "", pasted: "synthetic data")
            let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
            let before = try #require(await adapter.observePane(pane.paneID))
            await #expect(throws: AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)) {
                try await adapter.deliver(frame, to: "target", binding: pane.binding, authority: authority)
            }
            await #expect(throws: TmuxFlushRefusal.notAgent) {
                _ = try await adapter.promptDraft("target", binding: pane.binding)
            }
            #expect(await adapter.observePane(pane.paneID) == before)
        }
    }

    @Test func liveAgentInAnotherPaneCannotAuthorizeAShell() async throws {
        try await withAgent("agy", wrapped: true) { adapter, pane in
            let created = try await adapter.tmux(
                ["split-window", "-d", "-P", "-F", "#{pane_id}", "-t", pane.paneID, "/bin/zsh", "-f"],
                failure: AdapterError.deliveryFailed
            )
            var mismatched = pane
            mismatched.paneID = created.stdout.trimmingCharacters(in: .newlines)
            try #require(mismatched.paneID != pane.paneID)
            let candidate = try #require(TmuxWrappedAgent(mismatched))
            let probe = candidate.guarded("display-message -p allowed", refusal: "display-message -p refused")
            let result = try await adapter.tmux(probe, failure: AdapterError.deliveryFailed)
            #expect(result.stdout.trimmingCharacters(in: .newlines) == "refused")
        }
    }

    @Test func onlyASimpleForegroundInvocationCanQualify() {
        #expect(TmuxWrappedAgent.isForegroundCommand("agy --resume example; exec zsh", for: "agy"))
        #expect(TmuxWrappedAgent.isForegroundCommand("claude --prompt 'x <y> (z)'; exec zsh", for: "claude.exe"))
        for command in ["agy & wait", "agy & exec zsh", "agy | cat", "agy < file", "agy; read x",
                        "agy $(echo x)", "agy\nread x", "agy-helper", "codex", "echo agy; exec zsh"] {
            #expect(!TmuxWrappedAgent.isForegroundCommand(command, for: "agy"), "\(command)")
        }
    }
}

private extension TmuxPasteAgentTests {
    // A tiny raw editor that erases on BSpace, echoes the paste, confirms Enter and exits on C-q.
    static let editor = #"""
        #include <termios.h>
        #include <unistd.h>
        int main(void) {
            struct termios saved, raw;
            if (tcgetattr(0, &saved) < 0) return 1;
            raw = saved;
            cfmakeraw(&raw);
            if (tcsetattr(0, TCSANOW, &raw) < 0) return 1;
            write(1, "> abc", 5);
            char c;
            while (read(0, &c, 1) == 1 && c != 17) {
                if (c == 27) {
                    while (read(0, &c, 1) == 1 && c != 'F' && c != '~') {}
                    continue;
                }
                if (c == 127 || c == 8) write(1, "\b \b", 3);
                else if (c == '\r') write(1, "\r\nsubmitted\r\n", 13);
                else write(1, &c, 1);
            }
            tcsetattr(0, TCSANOW, &saved);
            return 0;
        }
        """#

    func withAgent(
        _ name: String, wrapped: Bool, exercise: (TmuxAdapter, TmuxAdapter.Session) async throws -> Void
    ) async throws {
        let socket = "hail-wrapper-\(UUID())"
        let runner = ProcessCommandRunner()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(socket)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("editor.c")
        try Self.editor.write(to: source, atomically: true, encoding: .utf8)
        let executable = directory.appendingPathComponent(name).path
        let built = try await runner.run("/usr/bin/cc", ["-o", executable, source.path])
        try #require(built.exitCode == 0, "\(built.errorText)")
        let command = wrapped ? "./\(name) --resume example; exec /bin/zsh -f" : "exec ./\(name)"
        let created = try await runner.run("tmux", [
            "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "target", "-c", directory.path,
            "-x", "200", "-y", "50", "/usr/bin/env", "PS1=fallback> ", "/bin/zsh", "-f", "-c", command
        ])
        try #require(created.exitCode == 0, "\(created.errorText)")
        var failure: (any Error)?
        do {
            let adapter = TmuxAdapter(runner: runner, socket: socket, pollInterval: nil)
            try #require(try await eventually { try await adapter.capture("target").contains("> abc") })
            let look = ["display-message", "-p", "-t", "target", "#{pane_current_command}"]
            let current = try await adapter.tmux(look, failure: AdapterError.captureFailed)
            try #require(current.stdout.trimmingCharacters(in: .newlines) == (wrapped ? "zsh" : name))
            try await exercise(adapter, adapter.verified("target", binding: nil))
        } catch {
            failure = error
        }
        _ = try await runner.run("tmux", ["-L", socket, "kill-server"])
        try? FileManager.default.removeItem(atPath: "/tmp/tmux-\(getuid())/\(socket)")
        if let failure { throw failure }
    }
}
