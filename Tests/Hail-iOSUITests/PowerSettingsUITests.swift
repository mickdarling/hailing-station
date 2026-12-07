import XCTest

final class PowerSettingsUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["SIMULATOR_UDID"] != nil else {
            throw XCTSkip("Power settings checks use synthetic archives on a simulator.")
        }
    }

    @MainActor
    func testPowerAtDefaultTextSize() {
        checkPower(textSize: "UICTContentSizeCategoryL")
    }

    @MainActor
    func testPowerAtLargestAccessibilityTextSize() {
        checkPower(textSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    @MainActor
    private func checkPower(textSize: String) {
        let app = XCUIApplication()
        app.launchArguments = [
            "-seed-power-settings", "-UIPreferredContentSizeCategoryName", textSize,
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        defer { app.terminate() }
        let advanced = app.buttons["settings.advanced.entry"]
        XCTAssertTrue(advanced.waitForExistence(timeout: 10))
        advanced.tap()
        let power = app.buttons["settings.power.entry"]
        reveal(power, in: app)
        power.tap()
        XCTAssertTrue(app.navigationBars["Power"].waitForExistence(timeout: 5))
        checkReadings(in: app)

        assertClipboard(nil, in: app)
        let copy = app.buttons["settings.power.copy"]
        reveal(copy, in: app)
        copy.tap()
        let summary = """
            Power summary (UTC): 2027-01-08 to 2027-01-15
            Ambient on: 6.0%/hour (1.0 hours unplugged)
            Ambient off: 1.0%/hour (1.0 hours unplugged)
            Privacy: 2.0%/hour (1.0 hours unplugged)
            Media: not enough data (0.5 hours unplugged)
            """
        assertClipboard(summary, in: app)
        checkClear(in: app)
        assertClipboard(summary, in: app)
    }

    @MainActor
    private func checkReadings(in app: XCUIApplication) {
        checkValue("ambientOn", label: "Ambient On", value: "6.0 percent per hour", in: app)
        capture(app, named: "power-battery-rate")
        checkValue("ambientOff", label: "Ambient Off", value: "1.0 percent per hour", in: app)
        checkValue("privacy", label: "Privacy", value: "2.0 percent per hour", in: app)
        checkValue("media", label: "Media", value: "Not enough unplugged time yet", in: app)
        checkValue("background-audio", label: "Background audio", value: "1.5 hours", in: app)
        checkValue("cpu", label: "CPU", value: "2.5 minutes", in: app)
        checkValue("network", label: "Network", value: "4.5 megabytes", in: app)
        capture(app, named: "power-daily-summary")
    }

    @MainActor
    private func checkClear(in app: XCUIApplication) {
        let clear = app.buttons["settings.power.clear"]
        reveal(clear, in: app)
        clear.tap()
        let confirmation = app.alerts["Clear power data?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Cancel"].tap()
        checkValue("network", label: "Network", value: "4.5 megabytes", in: app, towardTop: true)
        reveal(clear, in: app)
        clear.tap()
        confirmation.buttons["Clear"].tap()

        let empty = "Not enough unplugged time yet"
        let first = app.otherElements["settings.power.ambientOn"].firstMatch
        reveal(first, in: app, towardTop: true)
        let cleared = app.otherElements.matching(identifier: "settings.power.ambientOn")
            .matching(NSPredicate(format: "value == %@", empty)).firstMatch
        XCTAssertTrue(cleared.waitForExistence(timeout: 5))
        for (id, label) in [("ambientOff", "Ambient Off"), ("privacy", "Privacy"), ("media", "Media")] {
            checkValue(id, label: label, value: empty, in: app)
        }
        let noDaily = app.staticTexts["settings.power.no-daily-summary"]
        reveal(noDaily, in: app)
        XCTAssertEqual(noDaily.label, "No summary has arrived yet.")
    }

    @MainActor
    private func checkValue(
        _ id: String, label: String, value: String, in app: XCUIApplication, towardTop: Bool = false
    ) {
        let row = app.otherElements["settings.power.\(id)"].firstMatch
        reveal(row, in: app, towardTop: towardTop)
        XCTAssertEqual(row.label, label)
        XCTAssertEqual(row.value as? String, value)
        let frame = row.frame
        let viewport = app.frame
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThanOrEqual(frame.minX, viewport.minX)
        XCTAssertLessThanOrEqual(frame.maxX, viewport.maxX)
    }

    @MainActor
    private func assertClipboard(_ expected: String?, in app: XCUIApplication) {
        let probe = app.buttons["fixture.power.read-clipboard"]
        probe.tap()
        let observed = probe.value as? String
        if let expected {
            let bytes = observed.flatMap { Data(base64Encoded: $0) }
            let text = bytes.flatMap { String(data: $0, encoding: .utf8) }
            XCTAssertEqual(text, expected, "Clipboard: \(observed ?? "")")
        } else {
            XCTAssertEqual(observed, "Empty")
        }
    }

    @MainActor
    private func capture(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        let top = app.navigationBars.firstMatch.frame.maxY
        let bottom = app.buttons["fixture.power.read-clipboard"].frame.minY
        for _ in 0..<8 {
            let frame = element.exists ? element.frame : .zero
            if !frame.isEmpty, frame.minY >= top, frame.maxY <= bottom, element.isHittable { return }
            let scrollDown = frame.isEmpty ? !towardTop : frame.minY >= top
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollDown ? 0.78 : 0.32))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollDown ? 0.32 : 0.78))
            start.press(forDuration: 0.01, thenDragTo: end)
        }
        XCTAssertTrue(element.waitForExistence(timeout: 5), element.identifier)
        XCTAssertTrue(element.isHittable, element.identifier)
    }
}
