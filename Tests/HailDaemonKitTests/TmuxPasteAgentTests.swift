import Foundation
import Testing
@testable import HailDaemonKit

/// Framed paste and Enter against a scratch tmux server with synthetic input.
@Suite(.enabled(if: TmuxProbe.available), .serialized, .timeLimit(.minutes(1)))
struct TmuxPasteAgentTests {
    // #1544: the positive cases use the same explicit framed-paste authority as the shell refusals.
    @Test(arguments: ["claude", "agy", "cat", "python3", "node", "vim", "some-tui", "bashtop", "zshell-helper",
                      "kshell-tool", "tcsh-helper"])
    func framedPasteSubmitsToAnAllowedPane(foreground: String) async throws {
        try await withPane(foreground) { adapter, pane in
            var policy = Policy()
            try policy.allow("tmux:target", binding: pane.binding, tier: .open)
            let targetPolicy = TargetPolicyAuthority(store: InMemoryPolicyStore(policy))
            targetPolicy.update(policy)
            let generation = targetPolicy.snapshot(for: "tmux:target")
            let authority = RetainedDeliveryStages().composed(policy: generation, classification: .framedPaste)
            let framed = try PastedContent.frame(spoken: "summarise this", pasted: "x'; touch PWNED #\nsecond line")
            try await adapter.deliver(framed, to: "target", binding: pane.binding, authority: authority)
            let marker = String(framed.prefix { !$0.isWhitespace })
            #expect(try await eventually {
                let screen = try await adapter.capture("target")
                // The terminal echoes once, and the foreground program echoes again after Enter.
                return PastedContentTests.occurrences(of: marker, in: screen) == 2
            })
            if foreground == "cat" {
                try await adapter.deliver("echo still-usable", to: "target", binding: pane.binding)
                #expect(try await eventually { try await adapter.capture("target").contains("still-usable") })
            }
        }
    }

    // #1535, owner ruling live-98 (Option B): raw shells refuse framed paste and its Enter.
    // #1544: probe the shell with admitted authority, and separately refuse classification without authority.
    @Test(arguments: ["zsh", "bash", "sh", "fish", "dash", "-zsh", "-bash", "-sh", "-fish", "-dash"]
          + TmuxPasteEchoFixture.additionalShells)
    func framedPasteAndEnterRefuseRawShellsWithoutWriting(foreground: String) async throws {
        try await withPane(foreground) { adapter, pane in
            let before = try #require(await adapter.observePane(pane.paneID))
            let framed = try PastedContent.frame(spoken: "summarise this", pasted: "synthetic notes")
            let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
            let refusal = AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)
            await #expect(throws: refusal) {
                try await adapter.deliver(framed, to: "target", binding: pane.binding, authority: authority)
            }
            #expect(await adapter.observePane(pane.paneID) == before)
            #expect(await adapter.lastTails[pane.paneID] == nil)
            try await expectEnterRefused(adapter, pane: pane, framed: framed, refusal: refusal, authority: authority)
            #expect(await adapter.observePane(pane.paneID) == before)
            let control = TmuxDeliveryControl(target: "target", directClassification: .framedPaste)
            await #expect(throws: refusal) {
                try await adapter.enqueueDelivery(framed, binding: pane.binding, control: control)
            }
            #expect(await adapter.observePane(pane.paneID) == before)
            #expect(await adapter.lastTails[pane.paneID] == nil)
        }
    }

    private func expectEnterRefused(
        _ adapter: TmuxAdapter, pane: TmuxAdapter.Session, framed: String, refusal: AdapterError,
        authority: DeliveryAuthority
    ) async throws {
        // Isolate Enter with a previously admitted submission and leave the shell's input untouched.
        let control = TmuxDeliveryControl(target: "target", authority: authority)
        let ticket = await TmuxSubmissionTicket(
            control: control, executable: adapter.tmuxPath, base: TmuxAdapter.baseArguments(socket: adapter.socket),
            session: pane, buffer: "synthetic-buffer", payload: framed
        )
        try control.prepare(ticket)
        try ticket.admit {}
        await #expect(throws: refusal) { try await adapter.pressEnter(pane, control: control) }
        #expect(!control.didEnter)
    }

    func withPane(
        _ foreground: String, exercise: (TmuxAdapter, TmuxAdapter.Session) async throws -> Void
    ) async throws {
        let socket = "hail-paste-\(UUID().uuidString)"
        let runner = ProcessCommandRunner()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hail-paste-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let command = try await executable(foreground, in: directory, runner: runner)
        let created = try await runner.run(
            "tmux", ["-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "target",
                     "-x", "200", "-y", "50"] + command
        )
        try #require(created.exitCode == 0, "\(created.errorText)")
        var failure: (any Error)?
        do {
            let adapter = TmuxAdapter(runner: runner, socket: socket, pollInterval: nil)
            try await waitForForeground(foreground, adapter: adapter)
            try await exercise(adapter, adapter.verified("target", binding: nil))
        } catch {
            failure = error
        }
        _ = try await runner.run("tmux", ["-L", socket, "kill-server"])
        try? FileManager.default.removeItem(atPath: "/tmp/tmux-\(getuid())/\(socket)")
        if let failure { throw failure }
    }

    private func executable(
        _ foreground: String, in directory: URL, runner: ProcessCommandRunner
    ) async throws -> [String] {
        if foreground == "sh" {
            return ["/usr/bin/env", "ENV=/dev/null", "PS1=hail-scratch> ", "/bin/sh", "-i"]
        }
        if foreground == "cat" { return ["/bin/cat"] }
        return [try await TmuxPasteEchoFixture.compile(foreground, in: directory, runner: runner), "synthetic-echo"]
    }

    /// Polls to a 10 s deadline instead of sleeping a fixed time, so a loaded runner is not a failure (#208).
    func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    private func waitForForeground(_ foreground: String, adapter: TmuxAdapter) async throws {
        // macOS's /bin/sh may report as `sh` or as the shell it runs (`bash`).
        let normalized = String(foreground.dropFirst(foreground.hasPrefix("-") ? 1 : 0))
        let commands = foreground == "sh" ? ["sh", "bash"] : [foreground, normalized]
        let format = "#{pane_current_command}"
        let running = try await eventually {
            let result = try await adapter.tmux(["display-message", "-p", "-t", "target", format],
                                                failure: AdapterError.deliveryFailed)
            return commands.contains(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try #require(running, "expected one of \(commands)")
        if foreground == "sh" {
            try #require(try await eventually { try await adapter.capture("target").contains("hail-scratch>") })
        }
        if foreground.hasPrefix("-") {
            // Some tmux versions strip the dash themselves. Exercise the literal reported form as well.
            for (reported, match) in [(foreground, "1"), ("-" + foreground, "0")] {
                let literal = TmuxSubmissionTicket.isRawShellFormat.replacingOccurrences(of: format, with: reported)
                let result = try await adapter.tmux(["display-message", "-p", "-t", "target", literal],
                                                    failure: AdapterError.deliveryFailed)
                #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == match)
            }
        }
    }
}

enum TmuxPasteEchoFixture {
    static let additionalShells = ["ksh", "mksh", "csh", "tcsh", "-ksh", "-mksh", "-csh", "-tcsh"]

    static func framedAuthority(for pane: TmuxAdapter.Session) throws -> DeliveryAuthority {
        let target = "tmux:\(pane.name)"
        var policy = Policy()
        try policy.allow(target, binding: pane.binding, tier: .open)
        let owner = TargetPolicyAuthority(store: InMemoryPolicyStore(policy))
        owner.update(policy)
        return RetainedDeliveryStages().composed(policy: owner.snapshot(for: target), classification: .framedPaste)
    }

    // Compile the echo fixture under the requested name so tmux reports it as the foreground command.
    static func compile(_ foreground: String, in directory: URL, runner: ProcessCommandRunner) async throws -> String {
        let path = directory.appendingPathComponent(foreground).path
        let source = directory.appendingPathComponent("echo.c")
        try "#include <unistd.h>\nint main(void){char b[4096];ssize_t n;while((n=read(0,b,sizeof b))>0)write(1,b,n);}\n"
            .write(to: source, atomically: true, encoding: .utf8)
        let built = try await runner.run("/usr/bin/cc", ["-o", path, source.path])
        try #require(built.exitCode == 0, "\(built.errorText)")
        return path
    }
}
