import Foundation

enum TerminalInstallIdentity {
    // Swift initializes this once, including when several hosts negotiate their first hello concurrently.
    static let current = load(from: .standard)

    static func load(from defaults: UserDefaults) -> UUID {
        let key = "hailing-station.terminal-install-id.v1"
        if let saved = defaults.string(forKey: key), let id = UUID(uuidString: saved) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: key)
        return id
    }
}
