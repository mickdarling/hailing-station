import XCTest

final class RegularWidthPadFullScreenUITests: XCTestCase, ShellWindowUITestSupport {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testPortraitFullScreenButtonRestoresSidebar() throws {
        try checkFullScreenToggle(in: .portrait)
    }

    @MainActor
    func testLandscapeFullScreenButtonRestoresSidebar() throws {
        try checkFullScreenToggle(in: .landscapeLeft)
    }

    @MainActor
    private func checkFullScreenToggle(in orientation: UIDeviceOrientation) throws {
        let app = try launchRegularWidthPad(orientation: orientation, arguments: ["-seed-conversation", "1"])
        let sidebar = section("station", in: app)
        let toggle = app.buttons["station.chat-expand"]
        for _ in 0..<2 {
            assertToggle(toggle, expanded: false)
            toggle.tap()
            XCTAssertTrue(sidebar.wait(for: \.isHittable, toEqual: false, timeout: 5))
            assertToggle(toggle, expanded: true)
            toggle.tap()
            XCTAssertTrue(sidebar.wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
        assertToggle(toggle, expanded: false)
    }

    @MainActor
    private func assertToggle(_ toggle: XCUIElement, expanded: Bool) {
        waitUntilHittable(toggle)
        XCTAssertEqual(toggle.label, expanded ? "Show the station" : "Expand the conversation")
        XCTAssertEqual(toggle.value as? String, expanded ? "Full screen" : "Standard view")
    }
}
