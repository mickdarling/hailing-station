import XCTest

#if STATION_UI_FIXTURES
#if os(macOS)
extension ShellWindowStationScreenTests {
    @MainActor
    func testClassicMacSetupStillOpensFromTheStation() {
        let app = launchStation(shellEnabled: false)
        let setup = element("station.mac-setup-tool", in: app)
        reveal(setup, in: app)
        activate(setup)

        let window = stationWindow(in: app)
        XCTAssertTrue(text("Add a Mac address to begin.", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(window.buttons["Add Mac"].exists)
        let back = element("station.tool-back", in: window)
        activate(back)
        XCTAssertTrue(back.waitForNonExistence(timeout: 5))
        XCTAssertTrue(setup.waitForExistence(timeout: 5))
    }

    @MainActor
    func testDevicesShowsConfiguredMacsAndUpdatesTheirConnectionStateInPlace() {
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "destinations"])
        choose("devices", in: app)
        let page = element("station.devices.setup-page", in: stationWindow(in: app))
        let studio = element("station.devices.host.ui-test-seed", in: page)
        let annex = element("station.devices.host.annex", in: page)

        XCTAssertTrue(text("Studio Mac", in: studio).waitForExistence(timeout: 8))
        XCTAssertTrue(text("Annex Mac", in: annex).waitForExistence(timeout: 8))
        XCTAssertTrue(text("ready", in: studio).waitForExistence(timeout: 8))
        XCTAssertTrue(text("Workbench · tmux · Running", in: studio).waitForExistence(timeout: 8))
        XCTAssertTrue(text("Archive · tmux · Stopped", in: studio).exists)

        activate(studio.buttons["Disconnect"])
        XCTAssertTrue(text("disconnected", in: studio).waitForExistence(timeout: 8))
        XCTAssertTrue(text("ready", in: annex).waitForExistence(timeout: 8))
        activate(studio.buttons["Edit"])
        let name = studio.textFields.matching(NSPredicate(format: "value == %@", "Studio Mac")).firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        waitUntilHittable(studio.buttons["Save Mac"])
    }

    @MainActor
    private func text(_ value: String, in row: XCUIElement) -> XCUIElement {
        row.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", value, value)).firstMatch
    }
}
#endif
#endif

#if STATION_UI_FIXTURES
extension ShellWindowStationScreenTests {
    @MainActor
    func testAppearanceResizesTheSameRedesignedReply() {
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "ready",
                                                                "-seed-conversation", "3", "-overheard.show", "NO"])
        activate(destinationPicker(in: app))
        activate(element("Studio Mac · Workbench", in: app))
        let sentence = "Turn 3. The invented weather stays mild and the invented garden needs watering again."
        let text = app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", sentence, sentence))
            .firstMatch
        func openAppearance() {
            choose("settings", in: app)
            activate(element("station.settings.appearance", in: app))
        }
        func returnToStation() {
            activateButton("Done", in: app.buttons)
            choose("station", in: app)
            XCTAssertTrue(text.waitForExistence(timeout: 8))
        }
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        let initial = text.frame.height
        XCTAssertGreaterThan(initial, 0)
        openAppearance()
        let larger = app.buttons["appearance.text-size.larger"]
        let grow = larger.isEnabled
        let smaller = app.buttons["appearance.text-size.smaller"]
        activate(grow ? larger : smaller)
        returnToStation()
        let changed = text.frame.height
        XCTAssertGreaterThan(changed, 0)
        XCTAssertGreaterThan(grow ? changed : initial, grow ? initial : changed)
        openAppearance()
        activate(grow ? smaller : larger)
        returnToStation()
        XCTAssertEqual(text.frame.height, initial, accuracy: 0.5)
    }
}
#endif

#if STATION_UI_FIXTURES
extension ShellWindowStationScreenTests {
    /// The sessionAudio seed uses an in-memory peer and synthetic capture on both platforms.
    @MainActor
    func testMoveConversationStaysInlineWhenListeningAndScrolling() {
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "sessionAudio",
                                                                "-seed-conversation", "20"])
        let window = stationWindow(in: app)
        let rail = element("station.listening-privacy-rail", in: window)
        let move = element("station.ambient-listen-here", in: window)
        let privacy = element("station.rail.privacy", in: window)
        waitUntilHittable(rail)
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        XCTAssertEqual(move.label, "Move conversation here")
        let initial = move.frame
        activate(destinationPicker(in: app))
        activate(element("Studio Mac · Workbench", in: app))
        activate(rail)
        XCTAssertTrue(element("station.ambient-speaking", in: app).waitForExistence(timeout: 8))
        XCTAssertFalse(move.isEnabled)
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.55))
        #if os(macOS)
        start.scroll(byDeltaX: 0, deltaY: -240)
        #else
        start.press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.2)))
        #endif
        for control in [rail, move, privacy] {
            XCTAssertTrue(control.exists && window.frame.contains(control.frame))
            XCTAssertEqual(control.frame.midY, initial.midY, accuracy: 1)
            #if os(iOS)
            XCTAssertGreaterThanOrEqual(min(control.frame.height, control.frame.width), 44)
            #endif
        }
        XCTAssertEqual(move.frame.midX, initial.midX, accuracy: 1)
        XCTAssertLessThanOrEqual(rail.frame.maxX, move.frame.minX)
        XCTAssertLessThanOrEqual(move.frame.maxX, privacy.frame.minX)
    }
}
#endif
