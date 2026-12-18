import Darwin
import Foundation

/// A candidate for the narrow shell exception (#1603). A launch string alone never authorizes input.
/// Pin one child for the submission. tmux must find that same live foreground child again at each use.
struct TmuxWrappedAgent: Sendable {
    private let pane: String
    private let parent: pid_t
    private let shell: String
    private let child: pid_t
    private let agent: String

    init?(_ session: TmuxAdapter.Session) {
        guard session.paneID.wholeMatch(of: #/%[0-9]+/#) != nil,
              let pid = pid_t(session.panePID), pid > 1, String(pid) == session.panePID,
              let shell = Self.name(pid), ["zsh", "bash", "sh"].contains(shell) else { return nil }
        var children = [pid_t](repeating: 0, count: 2)
        let size = Int32(children.count * MemoryLayout<pid_t>.stride)
        guard proc_listchildpids(pid, &children, size) == 1, children[0] > 1,
              let agent = Self.name(children[0]), TmuxAdapter.agentCommands.contains(agent),
              Self.isWrapper(pid, for: agent) else { return nil }
        pane = session.paneID
        parent = pid
        self.shell = shell
        child = children[0]
        self.agent = agent
    }

    private static func name(_ pid: pid_t) -> String? {
        var bytes = [UInt8](repeating: 0, count: 64)
        let length = proc_name(pid, &bytes, UInt32(bytes.count))
        guard length > 0 else { return nil }
        return String(bytes: bytes.prefix(Int(length)), encoding: .utf8)
    }

    /// Require the *current* shell to be running a simple non-interactive command. An interactive shell
    /// can have a background child even in its own process group. Never log argv or pass it to tmux.
    private static func isWrapper(_ pid: pid_t, for agent: String) -> Bool {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= ARG_MAX else { return false }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return false }
        // argc, executable path, NUL padding, then argv (including argv[0]).
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc == 3 || argc == 4 else { return false }
        let fields = bytes.prefix(size).dropFirst(4).split(separator: 0, maxSplits: Int(argc) + 1)
        guard fields.count > argc else { return false }
        let args = fields.dropFirst(2).prefix(Int(argc) - 1).compactMap { String(bytes: $0, encoding: .utf8) }
        guard args.count == argc - 1 else { return false }
        let flags = Array(args.dropLast())
        guard [["-c"], ["-fc"], ["-f", "-c"]].contains(flags), let command = args.last else { return false }
        return isForegroundCommand(command, for: agent)
    }

    /// Recognize simple words and quoted literal arguments, never pipelines, background jobs, redirections
    /// or a second command that could consume input while the agent is alive.
    static func isForegroundCommand(_ command: String, for agent: String) -> Bool {
        let word = #/[a-zA-Z0-9_./:+@%=-]+|'[^'\n]*'|"[^"$\x60\\\n]*"/#
        var rest = command[...].drop(while: \.isWhitespace)
        guard let executable = rest.prefixMatch(of: word) else { return false }
        let name = executable.output.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            .split(separator: "/").last
        guard let name, name == agent || (name == "claude" && agent == "claude.exe") else { return false }
        rest = rest[executable.range.upperBound...]
        while let space = rest.prefixMatch(of: #/[ \t]+/#),
              let argument = rest[space.range.upperBound...].prefixMatch(of: word) {
            rest = rest[argument.range.upperBound...]
        }
        return rest.wholeMatch(of: #/[ \t]*(;[ \t]*exec[ \t]+(/bin/)?(zsh|bash|sh)([ \t]+-f)?)?[ \t]*/#) != nil
    }

    /// The shell job sees only numeric PIDs and allowlisted executable names. Check kernel names, parentage,
    /// process group, terminal foreground group and live states (never stopped or zombie). After the job,
    /// recheck the pane identity and shell inside tmux immediately before the fixed command.
    func guarded(_ command: String, refusal: String) -> [String] {
        let check = """
            /bin/ps -p \(parent),\(child) -o pid=,ppid=,pgid=,tpgid=,stat=,ucomm= | /usr/bin/awk '
            NF == 6 && $3 == \(parent) && $4 == \(parent) && $5 ~ /^[RSI]/ {
                if ($1 == \(parent) && $6 == "\(shell)") wrapper = 1
                if ($1 == \(child) && $2 == \(parent) && $6 == "\(agent)") agent = 1
            }
            END { exit !(wrapper && agent) }'
            """
        let matches = "#{&&:#{==:#{pane_pid},\(parent)},#{==:#{pane_current_command},\(shell)}}"
        let send = "if-shell -F -t \(pane) '\(matches)' '\(command)' '\(refusal)'"
        return ["if-shell", "-t", pane, check, send, refusal]
    }
}

extension TmuxAdapter {
    /// Local doctor advisory only. Count bound, allowed targets without capturing any pane or exposing argv.
    package func wrappedAgentCount(in policy: Policy) async -> Int {
        guard let sessions = try? await Self.listSessions(
            runner: runner, tmux: tmuxPath, baseArguments: Self.baseArguments(socket: socket)
        ) else { return 0 }
        return sessions.count { session in
            policy.targets["tmux:\(session.name)"]?.binding == session.binding && TmuxWrappedAgent(session) != nil
        }
    }
}
