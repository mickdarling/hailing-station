import XCTest

#if os(iOS)
final class ShellTabReselectionTests: XCTestCase, ShellWindowUITestSupport {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_UDID"] != nil)
    }

    @MainActor
    func testReselectingSettingsPopsAppearanceToRoot() throws {
        try XCTSkipUnless(device == "iphone", "Requires the iPhone tab bar.")
        let app = launchStation(arguments: ["-seed-navigation-shell"])
        let settings = app.buttons["station.tab.settings"]
        activate(settings)
        assertSettingsReselection(in: app, settings: settings)
    }

    @MainActor
    func testCompactPadShowsNativeSidebarBackAndKeepsSettingsTabTappable() throws {
        try XCTSkipUnless(device == "ipad", "Exercises the native iPad split view.")
        let app = launchStation(arguments: ["-seed-navigation-shell", "-fixture-compact-station-window"],
                                ipadPortrait: true)
        let settings = app.buttons["station.tab.settings"]
        let sidebarSettings = section("settings", in: app)
        #if !STATION_UI_FIXTURES
        try XCTSkipUnless(settings.exists, "Requires a compact iPad window.")
        #endif
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        XCTAssertFalse(sidebarSettings.isHittable, "The sidebar must be offscreen in the compact detail.")

        let stationBack = app.navigationBars["Station"].buttons["BackButton"]
        XCTAssertTrue(stationBack.waitForExistence(timeout: 5))
        XCTAssertEqual(stationBack.label, "Hailing Station", "Station has the native sidebar Back button.")
        waitUntilHittable(stationBack)
        activate(settings)
        assertSettingsReselection(in: app, settings: settings)
    }

    #if STATION_UI_FIXTURES
    @MainActor
    func testRegularPadSidebarRetainsStateAcrossSectionChanges() throws {
        try XCTSkipUnless(device == "ipad", "Exercises the regular-width iPad sidebar.")
        let app = launchStation(shellEnabled: true, arguments: ["-measure-sidebar-state"])
        let sidebarState = element("fixture.sidebar-state", in: app)
        XCTAssertTrue(sidebarState.waitForExistence(timeout: 5))
        let originalState = try XCTUnwrap(sidebarState.value as? String)
        XCTAssertFalse(originalState.isEmpty)
        XCTAssertFalse(app.buttons["station.tab.settings"].exists)
        waitUntilHittable(app.buttons["shell.sidebar.toggle"])

        choose("settings", in: app)
        waitUntilHittable(element("station.settings.appearance", in: app))
        XCTAssertEqual(sidebarState.value as? String, originalState)
        choose("devices", in: app)
        waitUntilHittable(element("station.devices.mac-setup", in: app))
        XCTAssertEqual(sidebarState.value as? String, originalState)
        choose("station", in: app)
        waitUntilHittable(element("station.connection", in: app))
        XCTAssertEqual(sidebarState.value as? String, originalState)
    }
    #endif

    @MainActor
    private func assertSettingsReselection(in app: XCUIApplication, settings: XCUIElement) {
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
