import Darwin
import Foundation

/// A noninteractive shell can remain the foreground group leader while waiting for its agent.
/// Pin the actual reader for this submission. Never infer it from a session name, argv text or a descendant.
struct TmuxPasteWrapper: Equatable, Sendable {
    private let directory: URL
    private let parent: pid_t
    private let shell: String
    private let child: pid_t
    private let name: String
    private let started: StartTime
    private let terminal: UInt32

    private struct StartTime: Equatable, Sendable {
        let seconds: UInt64
        let microseconds: UInt64
    }

    init?(panePID: String, policy: PolicyFile = .standard()) {
        guard let pid = pid_t(panePID), pid > 1,
              let wrapper = Self.foreground(pid, group: pid),
              let shell = Self.executable(wrapper), ["zsh", "bash", "sh", "fish", "dash", "ksh"].contains(shell),
              let child = Self.onlyChild(pid),
              let agent = Self.foreground(child, group: pid),
              agent.pbi_ppid == pid, agent.e_tdev == wrapper.e_tdev, Self.readsTerminal(child, device: agent.e_tdev),
              let name = Self.executable(agent), TmuxPasteAgents(policy: policy).contains(name),
              Self.commandShell(pid, shell: shell, agent: name) else { return nil }
        directory = policy.directory
        parent = pid
        self.shell = shell
        self.child = child
        self.name = name
        started = StartTime(seconds: agent.pbi_start_tvsec, microseconds: agent.pbi_start_tvusec)
        terminal = agent.e_tdev
    }

    func recheck() throws {
        let policy = PolicyFile(directory: directory)
        guard TmuxPasteWrapper(panePID: String(parent), policy: policy) == self else {
            throw AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)
        }
    }

    /// tmux cannot see a child in pane_current_command. Check the pinned child on the server for each
    /// write, then run the final pane and foreground comparison and the write together under if-shell -F.
    /// The shell sees only numeric PIDs and a validated ASCII identifier inside a fixed awk literal.
    /// No pane text, payload, command line or config path is ever interpolated.
    func guarded(_ write: String, pane: String, refusal: String) -> [String] {
        let check = "/bin/ps -p \(child) -o ppid=,pgid=,tpgid=,stat=,ucomm= | "
            + "/usr/bin/awk 'NF == 5 && $1 == \(parent) && $2 == $1 && $3 == $1 && "
            + "$4 ~ /^[RSI]/ && $5 == \"\(name)\" { ok=1 } END { exit !(ok && NR == 1) }'"
        let format = "#{&&:#{==:#{pane_pid},\(parent)},#{==:#{pane_current_command},\(shell)}}"
        let guarded = "if-shell -F -t \(pane) '\(format)' '\(write)' '\(refusal)'"
        return ["if-shell", "-t", pane, check, guarded, refusal]
    }

    private static func foreground(_ pid: pid_t, group: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == pid, info.pbi_uid == getuid(),
              info.pbi_status == SRUN || info.pbi_status == SSLEEP,
              info.pbi_pgid == group, info.e_tpgid == group,
              info.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0 else { return nil }
        return info
    }

    private static func onlyChild(_ pid: pid_t) -> pid_t? {
        var children = [pid_t](repeating: 0, count: 2)
        let count = children.withUnsafeMutableBytes {
            proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
        }
        return count == 1 && children[0] > 1 ? children[0] : nil
    }

    private static func readsTerminal(_ pid: pid_t, device: UInt32) -> Bool {
        var input = vnode_fdinfo()
        let size = Int32(MemoryLayout<vnode_fdinfo>.size)
        guard proc_pidfdinfo(pid, STDIN_FILENO, PROC_PIDFDVNODEINFO, &input, size) == size else { return false }
        let file = input.pvi.vi_stat
        return file.vst_mode & S_IFMT == S_IFCHR && file.vst_rdev == device
    }

    /// pbi_name is the kernel's longer process name. Never match a prefix of a truncated name.
    private static func executable(_ info: proc_bsdinfo) -> String? {
        withUnsafeBytes(of: info.pbi_name) { bytes in
            guard let end = bytes.firstIndex(of: 0) else { return nil }
            return String(bytes: bytes[..<end], encoding: .utf8)
        }
    }

    /// A short KERN_PROCARGS2 read can succeed with only the tail of the argument/environment region.
    /// Leave headroom and retry a full buffer rather than treating it as a complete argument list.
    static func commandShell(_ pid: pid_t, shell: String, agent: String) -> Bool {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        let maxSize = 1_048_576
        var needed = 0
        guard sysctl(&query, 3, nil, &needed, nil, 0) == 0, (1...maxSize).contains(needed) else { return false }

        var capacity = min(needed + 256, maxSize)
        for _ in 0..<3 {
            var bytes = [UInt8](repeating: 0, count: capacity)
            var count = capacity
            if sysctl(&query, 3, &bytes, &count, nil, 0) == 0 {
                guard (1...capacity).contains(count) else { return false }
                if count < capacity {
                    return matchesProcArgs(bytes.prefix(count), shell: shell, agent: agent)
                }
            } else if errno != ENOMEM {
                return false
            }
            guard capacity < maxSize else { return false }
            capacity = min(capacity * 2, maxSize)
        }
        return false
    }

    /// Skip alignment padding only after exec_path. Empty arguments occupy a slot and envp follows argv.
    static func matchesProcArgs(_ bytes: ArraySlice<UInt8>, shell: String, agent: String) -> Bool {
        let header = MemoryLayout<Int32>.size
        guard bytes.count >= header else { return false }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc == 3 else { return false }

        let path = bytes.dropFirst(header)
        guard let end = path.firstIndex(of: 0), end != path.startIndex else { return false }
        var remaining = path[end...].drop(while: { $0 == 0 })
        var argv: [String] = []
        for _ in 0..<Int(argc) {
            guard let nul = remaining.firstIndex(of: 0),
                  let argument = String(bytes: remaining[..<nul], encoding: .utf8) else { return false }
            argv.append(argument)
            remaining = remaining[(nul + 1)...]
        }
        guard argv.count == 3, !argv[0].isEmpty, argv[1] == "-c" else { return false }
        let invocation = argv[0].dropFirst(argv[0].hasPrefix("-") ? 1 : 0)
        let basename = invocation.split(separator: "/", omittingEmptySubsequences: false).last
        return basename?.lowercased() == shell && directLaunch(argv[2], shell: shell, agent: agent)
    }

    /// The shell and a background job can both read the same tty. Accept only a literal invocation of
    /// the verified executable with simple arguments, optionally followed by a return to the same shell.
    /// No expansion, evaluation, sourcing, redirects, pipelines or other commands.
    static func directLaunch(_ script: String, shell: String, agent: String) -> Bool {
        guard script.utf8.allSatisfy({ $0 < 128 }) else { return false }
        let parts = script.split(separator: ";", omittingEmptySubsequences: false)
        let returns = [" exec \(shell)", " exec /bin/\(shell)"]
        guard parts.count == 1 || (parts.count == 2 && returns.contains(String(parts[1]))) else { return false }
        let words = parts[0].split(separator: " ", omittingEmptySubsequences: false)
        guard let command = words.first,
              command == agent || (command.hasPrefix("/") && command.hasSuffix("/\(agent)")) else { return false }
        return words.allSatisfy { $0.wholeMatch(of: #/[A-Za-z0-9_./=:+-]+/#) != nil }
    }
}
