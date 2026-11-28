#if STATION_UI_FIXTURES && os(iOS) && targetEnvironment(simulator)
import XCTest

final class StationDockRoutesUITests: XCTestCase, ShellWindowUITestSupport {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testConfirmedDestinationOpensRoutesAndMoreCanOpenItAgain() {
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "destinations"])
        activate(destinationPicker(in: app))
        activate(element("Studio Mac · Workbench", in: app))
        XCTAssertTrue(app.buttons["station.talk"].wait(for: \.isEnabled, toEqual: true, timeout: 8))

        let more = element("station.voice-dock.more", in: app)
        let routes = element("station.voice-dock.routes", in: app)
        for _ in 0..<2 {
            activate(more)
            waitUntilHittable(routes)
            // Leave the menu open across the privacy rail's one-second refresh.
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            activate(routes)
            let picker = app.navigationBars["Audio routes"]
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            XCTAssertTrue(routes.waitForNonExistence(timeout: 5))
            // #1454, 2026-11-27 owner decision: open the route picker and keep idle audio inactive.
            let microphone = element("audio-routes.microphone", in: app)
            waitUntilHittable(microphone)
            XCTAssertTrue(microphone.label.contains("Audio inactive"))
            let automatic = app.buttons["Automatic"].firstMatch
            XCTAssertTrue(automatic.waitForExistence(timeout: 5))
            XCTAssertFalse(automatic.isEnabled)
            waitUntilHittable(app.staticTexts["Output"])
            XCTAssertTrue(app.staticTexts["Choose a microphone while audio is active."].exists)
            XCTAssertFalse(element("settings.audio.overview", in: app).exists)
            activateButton("Done", in: picker.buttons)
            XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
            waitUntilHittable(more)
        }
    }
}
#endif
