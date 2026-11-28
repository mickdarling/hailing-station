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
        let sidebar = section("station", in: app)
        waitForSidebarRowInWindow(sidebar, window: window)
        waitUntilHittable(sidebar)
        return app
        #else
        throw XCTSkip("Requires a regular-width iPad simulator.")
        #endif
    }

    func waitForSidebarRowInWindow(_ sidebar: XCUIElement, window: CGRect) {
        // A row can appear in the accessibility tree before XCTest can resolve an activation point.
        let onScreen = NSPredicate { element, _ in
            guard let row = element as? XCUIElement, row.exists else { return false }
            let frame = row.frame
            return !frame.isEmpty && window.contains(frame)
        }
        let placed = XCTNSPredicateExpectation(predicate: onScreen, object: sidebar)
        XCTAssertEqual(XCTWaiter.wait(for: [placed], timeout: 15), .completed,
                       "The sidebar row must be inside the window before checking its hit point.")
    }
}
