import Darwin
import Foundation

/// Only these commands can qualify a shell wrapper for framed paste. Prompt flushing has a separate policy.
struct TmuxPasteAgents {
    static let defaults: Set<String> = [
        "claude", "claude.exe", "codex", "agy", "antigravity", "antigravity-cli", "opencode"
    ]
    static let shells = [
        "zsh", "bash", "sh", "fish", "dash", "ksh", "mksh", "csh", "tcsh", "login",
        "ash", "bsh", "ksh93", "pdksh", "yash", "rbash", "rzsh", "nu", "pwsh", "powershell", "cmd",
        "rsh", "rksh", "osh", "xonsh", "elvish", "busybox"
    ]
    static let fileName = "paste-agents.json"
    private let commands: Set<String>

    init(policy: PolicyFile = .standard()) {
        commands = Self.defaults.union((try? Self.additional(in: policy)) ?? [])
    }

    func contains(_ name: String) -> Bool {
        Self.valid(name) && commands.contains(name)
    }

    /// Darwin's short process name can truncate. Require a complete name below that limit, and never
    /// put a shell, login alias or general-purpose launcher in the wrapper allowlist.
    static func valid(_ name: String) -> Bool {
        guard name.utf8.count <= 15, name.utf8.allSatisfy({ $0 < 128 }),
              name.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9._-]*/) != nil else { return false }
        let lower = name.lowercased()
        let stem = lower.hasSuffix(".exe") ? String(lower.dropLast(4)) : lower
        let launchers = ["node", "python", "python3", "env", "sudo", "su", "eval", "source", "exec", "command"]
        return !shells.contains(stem) && !launchers.contains(stem)
    }

    /// Same private directory and descriptor checks as policy.json. Never retain a previous grant on error.
    private static func additional(in policy: PolicyFile) throws -> [String] {
        guard let directory = try policy.openDirectory() else { return [] }
        defer { close(directory) }
        let descriptor = openat(directory, fileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return [] }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0, before.st_nlink == 1, before.st_size <= 8192 else { return [] }
        try PolicyFile.check(before, at: policy.directory.appendingPathComponent(fileName), type: S_IFREG)
        guard let data = try file.read(upToCount: 8193), data.count == before.st_size,
              fstat(descriptor, &after) == 0, after.st_size == before.st_size,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { return [] }
        let names = try JSONDecoder().decode([String].self, from: data)
        return names.allSatisfy(valid) ? names : []
    }
}
