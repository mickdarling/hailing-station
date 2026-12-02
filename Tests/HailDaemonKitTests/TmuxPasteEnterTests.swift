import Foundation
import Testing
@testable import HailDaemonKit

/// A scratch tmux pane changes foreground command between paste and Enter on the same target binding.
@Suite(.enabled(if: TmuxProbe.available), .serialized, .timeLimit(.minutes(1)))
struct TmuxPasteEnterTests {
    /// Reads the entire framed paste in raw mode, then execs the next foreground command on the same pane.
    private static let source = """
        #include <stdlib.h>
        #include <termios.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            struct termios saved;
            if (argc != 3 || tcgetattr(0, &saved) < 0) return 1;
            struct termios raw = saved;
            cfmakeraw(&raw);
            if (tcsetattr(0, TCSANOW, &raw) < 0) return 1;
            if (write(1, "reader ready\\r\\n", 14) != 14) return 1;
            for (size_t remaining = strtoul(argv[2], NULL, 10); remaining > 0;) {
                char bytes[256];
                ssize_t count = read(0, bytes, remaining < sizeof bytes ? remaining : sizeof bytes);
                if (count <= 0) return 1;
                remaining -= count;
            }
            if (tcsetattr(0, TCSANOW, &saved) < 0) return 1;
            execl(argv[1], argv[1], (char *)0);
            return 1;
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

    // #1544: the admitted framed-paste authority binds the later probe to the same pane.
    @Test(arguments: ["sh", "cat"] + TmuxPasteEchoFixture.additionalShells)
    func enterRechecksTheSamePaneAfterItsForegroundCommandChanges(_ foreground: String) async throws {
        let framed = try PastedContent.frame(spoken: "summarise this", pasted: "synthetic notes")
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
        let next = switch foreground {
        case "sh", "cat": "/bin/\(foreground)"
        default: try await TmuxPasteEchoFixture.compile(foreground, in: directory, runner: runner)
        }
        let created = try await runner.run(
            "tmux", ["-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "leaves",
                     "-x", "200", "-y", "50", "/usr/bin/env", "ENV=/dev/null", agent, next,
                     String(framed.utf8.count)]
        )
        try #require(created.exitCode == 0, "\(created.errorText)")
        var failure: (any Error)?
        do {
            let adapter = TmuxAdapter(runner: runner, socket: socket, pollInterval: nil)
            try await exerciseTransition(adapter, framed: framed, foreground: foreground)
        } catch {
            failure = error
        }
        _ = try await runner.run("tmux", ["-L", socket, "kill-server"])
        try? FileManager.default.removeItem(atPath: "/tmp/tmux-\(getuid())/\(socket)")
        if let failure { throw failure }
    }

    private func exerciseTransition(_ adapter: TmuxAdapter, framed: String, foreground: String) async throws {
        let look = ["display-message", "-p", "-t", "leaves", "#{pane_current_command}"]
        try #require(try await eventually {
            let result = try await adapter.tmux(look, failure: AdapterError.deliveryFailed)
            guard result.stdout.hasPrefix("claude") else { return false }
            return try await adapter.capture("leaves").contains("reader ready")
        })
        let pane = try await adapter.verified("leaves", binding: nil)
        let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
        let control = TmuxDeliveryControl(target: "leaves", authority: authority)
        _ = try await adapter.paste(framed, into: pane, control: control) {}
        let normalized = String(foreground.dropFirst(foreground.hasPrefix("-") ? 1 : 0))
        let commands = foreground == "sh" ? ["sh", "bash"] : [foreground, normalized]
        try #require(try await eventually {
            let result = try await adapter.tmux(look, failure: AdapterError.deliveryFailed)
            return commands.contains(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        })
        _ = try await adapter.verified("leaves", binding: pane.binding)
        let draft = "synthetic-draft"
        try await adapter.tmux(["send-keys", "-l", "-t", pane.paneID, draft], failure: AdapterError.deliveryFailed)
        try #require(try await eventually { try await adapter.capture("leaves").contains(draft) })
        let before = try #require(await adapter.observePane(pane.paneID))
        if foreground != "cat" {
            // #1535, owner ruling live-98 (Option B): Enter must leave the shell's existing draft untouched.
            await #expect(throws: AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)) {
                try await adapter.pressEnter(pane, control: control)
            }
            #expect(!control.didEnter)
            #expect(await adapter.observePane(pane.paneID) == before)
        } else {
            try await adapter.pressEnter(pane, control: control)
            #expect(control.didEnter)
            #expect(try await eventually {
                let screen = try await adapter.capture("leaves")
                return PastedContentTests.occurrences(of: draft, in: screen) == 2
            })
        }
    }
}
