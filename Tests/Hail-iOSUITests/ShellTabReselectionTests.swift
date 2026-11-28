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
        let app = try launchNaturallyCompactPad()
        let settings = app.buttons["station.tab.settings"]
        let sidebarSettings = section("settings", in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        XCTAssertFalse(sidebarSettings.isHittable, "The sidebar must be offscreen in the compact detail.")

        let stationBack = app.navigationBars["Station"].buttons["BackButton"]
        XCTAssertTrue(stationBack.waitForExistence(timeout: 5))
        XCTAssertEqual(stationBack.label, "Hailing Station", "Station has the native sidebar Back button.")
        waitUntilHittable(stationBack)
        activate(settings)
        assertSettingsReselection(in: app, settings: settings)
    }

    @MainActor
    func testCompactPadBackToSidebarHidesDetailAndTabs() throws {
        let app = try launchNaturallyCompactPad()
        let station = element("station.connection", in: app)
        let tabs = app.tabBars.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station.tab."))
        let sidebarSettings = section("settings", in: app)

        waitUntilHittable(station)
        waitUntilHittable(tabs["station.tab.settings"])
        XCTAssertFalse(sidebarSettings.isHittable)
        activate(app.navigationBars["Station"].buttons["BackButton"])
        waitUntilHittable(sidebarSettings)
        XCTAssertTrue(station.waitForNonExistence(timeout: 5), "Station's overlay must hide on the sidebar.")
        XCTAssertTrue(tabs.firstMatch.waitForNonExistence(timeout: 5), "The sidebar must have no section tabs.")

        activate(sidebarSettings)
        waitUntilHittable(tabs["station.tab.settings"])
        let appearance = element("station.settings.appearance", in: app)
        activate(appearance)
        let detail = element("appearance.settings", in: app)
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        waitUntilHittable(tabs["station.tab.settings"])
        activate(app.navigationBars["Appearance"].buttons["BackButton"])
        XCTAssertTrue(detail.waitForNonExistence(timeout: 5))
        waitUntilHittable(appearance)
        waitUntilHittable(tabs["station.tab.settings"])

        activate(app.navigationBars["Settings"].buttons["BackButton"])
        waitUntilHittable(sidebarSettings)
        XCTAssertTrue(appearance.waitForNonExistence(timeout: 5), "Settings detail must hide on the sidebar.")
        XCTAssertTrue(tabs.firstMatch.waitForNonExistence(timeout: 5), "The sidebar must have no section tabs.")

        choose("station", in: app)
        waitUntilHittable(station)
        waitUntilHittable(tabs["station.tab.settings"])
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
    private func launchNaturallyCompactPad() throws -> XCUIApplication {
        try XCTSkipUnless(device == "ipad", "Exercises the native iPad split view.")
        guard #available(iOS 26.0, *) else { throw XCTSkip("Requires the iPadOS 26 Stage Manager controls.") }

        let orientation = XCUIDevice.shared.orientation
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = orientation }
        XCUIDevice.shared.orientation = .portrait
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        activate(settings.staticTexts["Multitasking & Gestures"].firstMatch)
        let modePrefix = "com.apple.settings.multitaskingAndGestures."
        let stageManager = settings.buttons[modePrefix + "stageManager"]
        XCTAssertTrue(stageManager.waitForExistence(timeout: 5))
        if !stageManager.isSelected {
            let modes = ["fullScreenApps", "windowedApps"].map { settings.buttons[modePrefix + $0] }
            let originalMode = try XCTUnwrap(modes.first(where: \.isSelected))
            addTeardownBlock { @MainActor in
                settings.activate()
                self.activate(originalMode)
            }
            activate(stageManager)
        }

        let app = launchStation(arguments: ["-seed-navigation-shell"], ipadPortrait: true)
        let window = stationWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let width = window.frame.width
        if width > 450 {
            // Drag past the minimum width so iPadOS snaps the window to its narrowest size.
            let handle = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
                .withOffset(CGVector(dx: -9, dy: -9))
            handle.press(forDuration: 0.1, thenDragTo: handle.withOffset(CGVector(dx: 300 - width, dy: -100)))
        }
        XCTAssertLessThanOrEqual(window.frame.width, 450, "Stage Manager must resize the actual scene.")
        return app
    }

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
