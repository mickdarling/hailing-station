import Foundation
import Testing
@testable import HailCore

@Suite struct TerminalInstallIdentityTests {
    @Test func reopeningInstallDefaultsRetainsIdentityAndANewInstallGetsAnother() throws {
        let first = UUID().uuidString, second = UUID().uuidString
        let installed = try #require(UserDefaults(suiteName: first))
        let fresh = try #require(UserDefaults(suiteName: second))
        defer {
            installed.removePersistentDomain(forName: first)
            fresh.removePersistentDomain(forName: second)
        }
        let original = TerminalInstallIdentity.load(from: installed)
        let reopened = try #require(UserDefaults(suiteName: first))
        #expect(TerminalInstallIdentity.load(from: reopened) == original)
        #expect(TerminalInstallIdentity.load(from: fresh) != original)
    }
}
