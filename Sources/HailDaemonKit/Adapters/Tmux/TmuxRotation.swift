#if os(macOS)
import Darwin
import Foundation

/// Only literal tokens reach tmux's command parser. All arguments, including agent options, must
/// match an owner-configured vector. Interpreters and script launchers are intentionally unsupported.
struct RotationProcess: Sendable {
    var trustedBinary: @Sendable (String) -> Bool = trusted
    var executable: @Sendable (pid_t) -> String? = foregroundExecutable
    var descendsFrom: @Sendable (pid_t, pid_t) -> Bool = descendant

    func isAgent(_ pid: pid_t) -> Bool {
        guard let path = executable(pid),
              TmuxAdapter.agentCommands.contains((path as NSString).lastPathComponent) else { return false }
        return trustedBinary(path)
    }

    func permits(_ command: [String], grant: TargetPolicy) -> Bool {
        guard let path = command.first, path.hasPrefix("/"), grant.allowedRotationCommands.contains(command),
              TmuxAdapter.agentCommands.contains((path as NSString).lastPathComponent),
              command.allSatisfy({ $0.wholeMatch(of: #/[A-Za-z0-9_./:@+=-]+/#) != nil }) else { return false }
        return trustedBinary(path)
    }

    private static func trusted(_ path: String) -> Bool {
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        guard String(cString: resolved) == path,
              (try? CodexLauncher.ancestorsAreTrusted((path as NSString).deletingLastPathComponent)) == true
        else { return false }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        var magic: UInt32 = 0
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o6022 == 0, access(path, X_OK) == 0,
              !CodexLauncher.hasExtendedACL(descriptor: descriptor),
              read(descriptor, &magic, 4) == 4 else { return false }
        // Native Mach-O or universal Mach-O. A shebang would otherwise start an interpreter.
        return [0xfeedfacf, 0xbebafeca, 0xbfbafeca].contains(magic)
    }

    private static func process(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid(), info.pbi_pid == pid else { return nil }
        return info
    }

    private static func foregroundExecutable(_ pid: pid_t) -> String? {
        guard let info = process(pid), info.pbi_pgid == pid, info.e_tpgid == pid,
              info.pbi_status == SRUN || info.pbi_status == SSLEEP else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &bytes, UInt32(bytes.count))
        guard length > 0 else { return nil }
        return String(bytes: bytes.prefix(Int(length)), encoding: .utf8)
    }

    /// The caller is supplied by LOCAL_PEERPID. Neither a command-line peer name nor TMUX_PANE
    /// proves the caller belongs to that peer.
    private static func descendant(_ caller: pid_t, of ancestor: pid_t) -> Bool {
        var current = caller
        for _ in 0..<64 {
            guard let info = process(current) else { return false }
            if current == ancestor { return true }
            current = pid_t(info.pbi_ppid)
        }
        return false
    }
}

extension TmuxAdapter.Session {
    var rotationPID: pid_t? {
        guard id.wholeMatch(of: #/\$[0-9]+/#) != nil, created.wholeMatch(of: #/[0-9]+/#) != nil,
              paneID.wholeMatch(of: #/%[0-9]+/#) != nil, let pid = pid_t(panePID),
              pid > 1, String(pid) == panePID, name.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil else { return nil }
        return pid
    }

    func replacesOnlyPID(of prior: String) -> Bool {
        guard rotationPID != nil, let suffix = prior.split(separator: ":").last,
              let old = pid_t(suffix), old > 1, old != rotationPID else { return false }
        return prior == "\(id)@\(created)/\(paneID):\(old)"
    }

    /// Evaluate the active pane in the named session inside the tmux server, then respawn that
    /// exact pane and emit the new identity in the same command queue. Never adopt a later PID.
    func respawnArguments(_ command: [String]) -> [String] {
        let identity = "#{session_id}@#{session_created}/#{pane_id}:#{pane_pid}"
        let matches = "#{==:\(identity),\(binding)}"
        let active = "#{&&:#{==:#{session_name},\(name)},#{==:#{pane_dead},0}}"
        let launch = "exec " + command.joined(separator: " ")
        let action = "respawn-pane -k -t \(paneID) '\(launch)' ; "
            + "display-message -p -t \(paneID) '\(identity)'"
        return ["if-shell", "-F", "-t", "\(id):", "#{&&:\(matches),\(active)}", action, "display-message -p refused"]
    }
}

extension TmuxAdapter {
    func rotationSessions() async throws -> [String: Session] {
        // remain-on-exit can retain a dead pane and its last PID. Never infer liveness from a
        // recycled PID. Require tmux to report the active pane alive on every observation.
        let result = try await tmux(["list-sessions", "-F", "#{pane_dead}|" + Self.listFormat],
                                    failure: AdapterError.captureFailed)
        var byID: [String: Session] = [:]
        for line in result.stdout.split(whereSeparator: \.isNewline) where line.hasPrefix("0|") {
            guard let session = Self.parseSessions(String(line.dropFirst(2))).first else {
                throw TargetChangeError.bindingMismatch
            }
            guard byID.updateValue(session, forKey: "tmux:\(session.name)") == nil else {
                throw TargetChangeError.bindingMismatch
            }
        }
        return byID
    }

    func rotate(_ session: Session, command: [String], process: RotationProcess) async throws -> String {
        let result = try await tmux(session.respawnArguments(command), failure: AdapterError.deliveryFailed)
        let observed = result.stdout.trimmingCharacters(in: .newlines)
        // tmux reports the fork before exec. Wait only for that child and never approve the shell.
        for _ in 0..<25 {
            guard let live = try await rotationSessions()["tmux:\(session.name)"],
                  live.binding == observed, live.replacesOnlyPID(of: session.binding),
                  let pid = live.rotationPID else { throw TargetChangeError.bindingMismatch }
            if process.executable(pid) == command.first { return observed }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TargetChangeError.untrustedExecutable
    }
}
#endif
