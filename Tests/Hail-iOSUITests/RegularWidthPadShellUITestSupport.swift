import XCTest

@MainActor
extension ShellWindowUITestSupport {
    func launchRegularWidthPad(
        orientation: UIDeviceOrientation, arguments: [String] = []
    ) throws -> XCUIApplication {
        #if targetEnvironment(simulator)
        try XCTSkipUnless(device == "ipad", "Requires a regular-width iPad simulator.")
        let previousOrientation = XCUIDevice.shared.orientation
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = orientation
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launchArguments = ["-reset-station-state"]
            app.launch()
            app.terminate()
            XCUIDevice.shared.orientation = previousOrientation
        }
        app.launchArguments = ["-reset-station-state", "-seed-navigation-shell"] + arguments
        app.launch()
        let window = stationWindow(in: app).frame
        XCTAssertTrue(app.buttons["shell.sidebar.toggle"].firstMatch.waitForExistence(timeout: 5),
                      "Test requires regular width")
        XCTAssertEqual(window.width > window.height, orientation.isLandscape)
        waitUntilHittable(section("station", in: app))
        return app
        #else
        throw XCTSkip("Requires a regular-width iPad simulator.")
        #endif
    }
}
