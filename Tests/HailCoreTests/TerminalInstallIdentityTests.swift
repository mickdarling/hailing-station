import Foundation
import Security
import Testing
@testable import HailCore

@Suite struct TerminalInstallIdentityTests {
    @Test func productionKeychainQueriesUseLocalStorage() {
        let item = TerminalInstallIdentity.keychainItem(for: UUID())
        for query in [TerminalInstallIdentity.keychainQuery, item] {
            #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
            #if os(macOS)
            #expect(query[kSecUseDataProtectionKeychain as String] == nil)
            #else
            #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #endif
        }
        #if os(macOS)
        #expect(item[kSecAttrAccessible as String] == nil)
        #else
        let deviceOnly = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        #expect(item[kSecAttrAccessible as String] as? String == deviceOnly)
        #endif
    }

    @Test func copiedPreferencesCannotCopyTerminalIdentity() throws {
        let first = UUID().uuidString, second = UUID().uuidString
        let installed = try #require(UserDefaults(suiteName: first))
        let restored = try #require(UserDefaults(suiteName: second))
        defer {
            installed.removePersistentDomain(forName: first)
            restored.removePersistentDomain(forName: second)
        }
        let oldKey = "hailing-station.terminal-install-id.v1"
        let oldID = UUID()
        installed.set(oldID.uuidString, forKey: oldKey)
        restored.setPersistentDomain(try #require(installed.persistentDomain(forName: first)), forName: second)
        #expect(restored.string(forKey: oldKey) == oldID.uuidString)

        // #1456 install identity: the per-install ID survives reopening, while a device
        // restored from copied defaults generates its own device-only item.
        var firstDevice: UUID?, secondDevice: UUID?
        let original = TerminalInstallIdentity.load(read: { firstDevice }, add: { firstDevice = $0; return true })
        let reopened = TerminalInstallIdentity.load(read: { firstDevice }, add: { _ in false })
        let copied = TerminalInstallIdentity.load(read: { secondDevice }, add: { secondDevice = $0; return true })
        #expect(reopened == original)
        #expect(copied != original && copied != oldID && original != oldID)
    }

    @Test func simultaneousCreationReusesTheWinningItem() {
        let winner = UUID()
        var saved: UUID?
        let result = TerminalInstallIdentity.load(read: { saved }, add: { _ in saved = winner; return false })
        #expect(result == winner)
    }
}
