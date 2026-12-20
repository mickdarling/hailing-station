#if STATION_UI_FIXTURES && os(iOS) && targetEnvironment(simulator)
import XCTest

final class VoiceDockLayoutUITests: XCTestCase, ShellWindowUITestSupport {
    // Mick's #1628 decision puts Interrupt directly between Paste and Privacy, even on portrait iPhone.
    @MainActor
    func testPortraitDock() throws {
        try XCTSkipUnless(device == "iphone")
        let app = launchStation(arguments: ["-seed-navigation-shell", "-seed-station-state", "ready"])
        let controls = dockControls(in: app)
        let window = stationWindow(in: app).frame
        let paste = controls[1].frame
        let interrupt = controls[2].frame
        for control in controls {
            waitUntilHittable(control)
            XCTAssertTrue(window.contains(control.frame), control.debugDescription)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
        }
        for (previous, next) in zip(controls, controls.dropFirst()) {
            XCTAssertLessThanOrEqual(previous.frame.maxX, next.frame.minX)
            XCTAssertEqual(next.frame.minY, paste.minY, accuracy: 1)
            XCTAssertEqual(next.frame.height, paste.height, accuracy: 1)
            XCTAssertEqual(next.frame.width, paste.width, accuracy: 1)
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        activate(controls[4])
        waitUntilHittable(element("station.voice-dock.routes", in: app))
        // UIKit may expose an action as either role. Exclude only the dock button behind the menu.
        let roles = [XCUIElement.ElementType.button, .menuItem].map(\.rawValue)
        let duplicates = app.descendants(matching: .any).matching(
            NSPredicate(format: "elementType IN %@ AND label == %@", roles, "Interrupt")
        )
        XCTAssertFalse(duplicates.allElementsBoundByIndex.contains { $0.frame != interrupt })
    }

    @MainActor
    func testAccessibilityDockStacks() throws {
        try XCTSkipUnless(device == "iphone")
        let app = launchStation(arguments: [
            "-seed-navigation-shell", "-seed-station-state", "recording",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"
        ])
        let controls = dockControls(in: app)
        for (previous, next) in zip(controls, controls.dropFirst()) {
            XCTAssertLessThanOrEqual(previous.frame.maxY, next.frame.minY)
            XCTAssertEqual(next.frame.width, previous.frame.width, accuracy: 1)
            XCTAssertGreaterThanOrEqual(next.frame.height, 44)
        }
    }

    @MainActor
    private func dockControls(in app: XCUIApplication) -> [XCUIElement] {
        XCUIDevice.shared.orientation = .portrait
        let portrait = NSPredicate { element, _ in
            guard let window = element as? XCUIElement, window.exists else { return false }
            return window.frame.height > window.frame.width
        }
        let ready = XCTNSPredicateExpectation(predicate: portrait, object: stationWindow(in: app))
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        let talk = app.buttons["station.talk"]
        XCTAssertTrue(talk.waitForExistence(timeout: 8))
        return [talk] + ["paste", "escape", "privacy", "more"].map { app.buttons["station.voice-dock.\($0)"] }
    }
}
#endif
