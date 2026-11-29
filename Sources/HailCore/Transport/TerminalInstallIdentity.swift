import Foundation
import Security

enum TerminalInstallIdentity {
    // Swift initializes this once, including when several hosts negotiate their first hello concurrently.
    static let current = load(read: read, add: add)

    // Never import the former preference value. Another device may have restored a copy of that preference.
    static func load(read: () -> UUID?, add: (UUID) -> Bool) -> UUID {
        if let saved = read() { return saved }
        let id = UUID()
        // Another process with the same app identity may have created the item first.
        if add(id) { return id }
        // If the keychain is unavailable, keep a fresh process-local ID.
        return read() ?? id
    }

    static var keychainQuery: [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "hailing-station",
            kSecAttrAccount as String: "terminal-install-id.v2"
        ]
        // Direct Mac builds lack the entitlement for the data protection keychain.
        #if !os(macOS)
        attributes[kSecUseDataProtectionKeychain as String] = true
        #endif
        attributes[kSecAttrSynchronizable as String] = false
        return attributes
    }

    private static func read() -> UUID? {
        var lookup = keychainQuery
        lookup[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data,
              let string = String(data: data, encoding: .utf8) else { return nil }
        return UUID(uuidString: string)
    }

    static func keychainItem(for id: UUID) -> [String: Any] {
        var item = keychainQuery
        #if !os(macOS)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        item[kSecValueData as String] = Data(id.uuidString.utf8)
        return item
    }

    private static func add(_ id: UUID) -> Bool {
        SecItemAdd(keychainItem(for: id) as CFDictionary, nil) == errSecSuccess
    }
}
