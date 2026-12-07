import UIKit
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
        checkPower(textSize: .large)
    }

    @MainActor
    func testPowerAtLargestAccessibilityTextSize() {
        checkPower(textSize: .accessibilityExtraExtraExtraLarge)
    }

    @MainActor
    private func checkPower(textSize: UIContentSizeCategory) {
        let app = XCUIApplication()
        app.launchArguments = [
            "-seed-power-settings", "-UIPreferredContentSizeCategoryName", textSize.rawValue,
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
        checkReadings(in: app, textSize: textSize)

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
    private func checkReadings(in app: XCUIApplication, textSize: UIContentSizeCategory) {
        let traits = UITraitCollection(preferredContentSizeCategory: textSize)
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        let top = app.navigationBars["Power"].frame.maxY
        let bottom = app.buttons["fixture.power.read-clipboard"].frame.minY
        let viewport = CGRect(x: app.frame.minX, y: top, width: app.frame.width, height: bottom - top)

        func checkReading(_ id: String, _ label: String, _ spoken: String, _ displayed: String) {
            let (row, measurement) = checkValue(id, label: label, value: spoken, in: app)
            let frame = measurement.frame
            XCTAssertFalse(frame.isEmpty, id)
            // The row and its text can round to different fractions of a point.
            XCTAssertTrue(row.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(id): \(frame) outside row \(row)")
            XCTAssertTrue(viewport.contains(frame), "\(id): \(frame) outside viewport \(viewport)")
            // The full string must fit in the Text itself at this Dynamic Type size.
            let fullSize = (displayed as NSString).size(withAttributes: [.font: font])
            XCTAssertGreaterThanOrEqual(frame.width + 1, fullSize.width, displayed)
            XCTAssertGreaterThanOrEqual(frame.height + 1, fullSize.height, displayed)
        }

        checkReading("ambientOn", "Ambient On", "6.0 percent per hour", "6.0%/h")
        capture(app, named: "power-battery-rate")
        checkReading("ambientOff", "Ambient Off", "1.0 percent per hour", "1.0%/h")
        checkReading("privacy", "Privacy", "2.0 percent per hour", "2.0%/h")
        checkValue("media", label: "Media", value: "Not enough unplugged time yet", in: app)
        checkReading("background-audio", "Background audio", "1.5 hours", "1.5 h")
        checkReading("cpu", "CPU", "2.5 minutes", "2.5 min")
        checkReading("network", "Network", "4.5 megabytes", "4.5 MB")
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
        let first = app.staticTexts["settings.power.ambientOn.measurement"].firstMatch
        reveal(first, in: app, towardTop: true)
        let cleared = app.staticTexts.matching(identifier: "settings.power.ambientOn.measurement")
            .matching(NSPredicate(format: "label == %@", empty)).firstMatch
        XCTAssertTrue(cleared.waitForExistence(timeout: 5))
        for (id, label) in [("ambientOff", "Ambient Off"), ("privacy", "Privacy"), ("media", "Media")] {
            checkValue(id, label: label, value: empty, in: app)
        }
        let noDaily = app.staticTexts["settings.power.no-daily-summary"]
        reveal(noDaily, in: app)
        XCTAssertEqual(noDaily.label, "No summary has arrived yet.")
    }

    @MainActor
    @discardableResult
    private func checkValue(
        _ id: String, label: String, value: String, in app: XCUIApplication, towardTop: Bool = false
    ) -> (row: CGRect, measurement: XCUIElement) {
        let row = app.otherElements["settings.power.\(id)"].firstMatch
        let measurement = row.staticTexts["settings.power.\(id).measurement"].firstMatch
        reveal(measurement, in: app, towardTop: towardTop)
        XCTAssertTrue(row.staticTexts[label].exists)
        XCTAssertEqual(measurement.label, value)
        let frame = row.frame
        let viewport = app.frame
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThanOrEqual(frame.minX, viewport.minX)
        XCTAssertLessThanOrEqual(frame.maxX, viewport.maxX)
        return (frame, measurement)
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
