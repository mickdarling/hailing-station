import XCTest

#if os(iOS)
final class ShellTabReselectionTests: XCTestCase, ShellWindowUITestSupport {
    @MainActor
    func testReselectingSettingsPopsAppearanceToRoot() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_UDID"] != nil)
        try XCTSkipUnless(device == "iphone", "Requires the iPhone tab bar.")
        let app = launchStation(arguments: ["-seed-navigation-shell"])
        let settings = app.buttons["station.tab.settings"]
        activate(settings)
        let appearance = element("station.settings.appearance", in: app)
        activate(appearance)
        let detail = element("appearance.settings", in: app)
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        activate(settings)
        XCTAssertTrue(detail.waitForNonExistence(timeout: 5))
        waitUntilHittable(appearance)
        waitUntilHittable(element("settings.listening.entry", in: app))
    }
}
#endif
