import Foundation
import Testing
@testable import HailDaemonKit

/// Framed paste and Enter against a scratch tmux server with synthetic input.
@Suite(.enabled(if: TmuxProbe.available), .serialized, .timeLimit(.minutes(1)))
struct TmuxPasteAgentTests {
    // #1535, owner direction 2026-11-30: a paste reaches an allowed pane regardless of its foreground command.
    @Test(arguments: ["claude", "agy", "cat", "sh"])
    func framedPasteSubmitsToAnAllowedPane(foreground: String) async throws {
        let socket = "hail-paste-\(UUID().uuidString)"
        let runner = ProcessCommandRunner()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hail-paste-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let command = try await executable(foreground, in: directory, runner: runner)
        let created = try await runner.run(
            "tmux", ["-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "target",
                     "-x", "200", "-y", "50", command]
        )
        try #require(created.exitCode == 0, "\(created.errorText)")
        var failure: (any Error)?
        do {
            try await exercise(foreground, runner: runner, socket: socket)
        } catch {
            failure = error
        }
        _ = try await runner.run("tmux", ["-L", socket, "kill-server"])
        try? FileManager.default.removeItem(atPath: "/tmp/tmux-\(getuid())/\(socket)")
        if let failure { throw failure }
    }

    private func executable(
        _ foreground: String, in directory: URL, runner: ProcessCommandRunner
    ) async throws -> String {
        if foreground == "cat" || foreground == "sh" { return "/bin/\(foreground)" }
        // Compile the echo fixture under the requested name so tmux reports it as the foreground command.
        let path = directory.appendingPathComponent(foreground).path
        let source = directory.appendingPathComponent("echo.c")
        try "#include <unistd.h>\nint main(void){char b[4096];ssize_t n;while((n=read(0,b,sizeof b))>0)write(1,b,n);}\n"
            .write(to: source, atomically: true, encoding: .utf8)
        let built = try await runner.run("/usr/bin/cc", ["-o", path, source.path])
        try #require(built.exitCode == 0, "\(built.errorText)")
        return path
    }

    /// Polls to a 10 s deadline instead of sleeping a fixed time, so a loaded runner is not a failure (#208).
    private func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    private func exercise(_ foreground: String, runner: ProcessCommandRunner, socket: String) async throws {
        // macOS's /bin/sh may report as `sh` or as the shell it runs (`bash`).
        let commands = foreground == "sh" ? ["sh", "bash"] : [foreground]
        let look = ["-L", socket, "display-message", "-p", "-t", "target", "#{pane_current_command}"]
        let running = try await eventually {
            let result = try await runner.run("tmux", look)
            return commands.contains(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try #require(running, "expected one of \(commands)")
        let adapter = TmuxAdapter(runner: runner, socket: socket, pollInterval: nil)
        let binding = try #require(try await adapter.listTargets().first { $0.name == "target" }?.binding)
        var policy = Policy()
        try policy.allow("tmux:target", binding: binding, tier: .open)
        let targetPolicy = TargetPolicyAuthority(store: InMemoryPolicyStore(policy))
        targetPolicy.update(policy)
        let authority = targetPolicy.snapshot(for: "tmux:target").deliveryAuthority
        let framed = try PastedContent.frame(spoken: "summarise this", pasted: "x'; touch PWNED #\nsecond line")
        try await adapter.deliver(framed, to: "target", binding: binding, authority: authority)
        let marker = String(framed.prefix { !$0.isWhitespace })
        #expect(try await eventually {
            let screen = try await adapter.capture("target")
            if foreground == "sh" {
                // The generated begin marker is an inert, nonexistent command. Its diagnostic proves Enter arrived.
                return screen.split(whereSeparator: \.isNewline).contains {
                    $0.contains(marker) && $0.hasSuffix("not found")
                }
            }
            // The terminal echoes the paste once. The foreground program echoes it again after the Enter.
            return PastedContentTests.occurrences(of: marker, in: screen) == 2
        })
        if foreground == "cat" {
            try await adapter.deliver("echo still-usable", to: "target", binding: binding)
            #expect(try await eventually { try await adapter.capture("target").contains("still-usable") })
        }
    }
}
