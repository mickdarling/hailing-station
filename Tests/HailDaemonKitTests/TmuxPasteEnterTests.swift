import Foundation
import Testing
@testable import HailDaemonKit

/// A scratch tmux pane changes foreground command between paste and Enter on the same target binding.
@Suite(.enabled(if: TmuxProbe.available), .serialized, .timeLimit(.minutes(1)))
struct TmuxPasteEnterTests {
    /// Reads one chunk without waiting for a line, then becomes /bin/sh, which keeps the rest of the line unsubmitted.
    private static let source = """
        #include <termios.h>
        #include <unistd.h>
        int main(void) {
            struct termios t; tcgetattr(0, &t); struct termios raw = t; raw.c_lflag &= ~(ICANON | ECHO);
            tcsetattr(0, TCSANOW, &raw); char b[16]; read(0, b, sizeof b); tcsetattr(0, TCSANOW, &t);
            execl("/bin/sh", "sh", (char *)0); return 1;
        }
        """

    private func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    // #1535, owner direction 2026-11-30: a foreground command change alone no longer vetoes Enter.
    @Test func enterReachesTheSamePaneAfterItsForegroundCommandChanges() async throws {
        let socket = "hail-enter-\(UUID().uuidString)"
        let runner = ProcessCommandRunner()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hail-enter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = directory.appendingPathComponent("claude").path
        let file = directory.appendingPathComponent("leaves.c")
        try Self.source.write(to: file, atomically: true, encoding: .utf8)
        let built = try await runner.run("/usr/bin/cc", ["-o", agent, file.path])
        try #require(built.exitCode == 0, "\(built.errorText)")
        let created = try await runner.run(
            "tmux", ["-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "leaves",
                     "-x", "200", "-y", "50", agent]
        )
        try #require(created.exitCode == 0, "\(created.errorText)")
        var failure: (any Error)?
        do {
            let adapter = TmuxAdapter(runner: runner, socket: socket, pollInterval: nil)
            let look = ["-L", socket, "display-message", "-p", "-t", "leaves", "#{pane_current_command}"]
            let ready = try await eventually { try await runner.run("tmux", look).stdout.hasPrefix("claude") }
            try #require(ready, "the pane never ran claude")
            let framed = try PastedContent.frame(spoken: "summarise this", pasted: "synthetic notes")
            let binding = try #require(try await adapter.listTargets().first { $0.name == "leaves" }?.binding)
            try await adapter.deliver(framed, to: "leaves", binding: binding)
            // The shell reports the remaining part of the begin marker as a nonexistent command after Enter.
            let markerTail = String(framed.prefix { !$0.isWhitespace }.dropFirst(16))
            #expect(try await eventually {
                let screen = try await adapter.capture("leaves")
                return screen.split(whereSeparator: \.isNewline).contains {
                    $0.contains(markerTail) && $0.hasSuffix("not found")
                }
            })
        } catch {
            failure = error
        }
        _ = try await runner.run("tmux", ["-L", socket, "kill-server"])
        try? FileManager.default.removeItem(atPath: "/tmp/tmux-\(getuid())/\(socket)")
        if let failure { throw failure }
    }
}
