import XCTest
#if STATION_UI_FIXTURES && os(iOS) && targetEnvironment(simulator)
import notify
#endif

final class ShellWindowStationScreenTests: XCTestCase, ShellWindowUITestSupport {
    override func setUpWithError() throws {
        continueAfterFailure = false
        #if os(iOS) && !targetEnvironment(simulator)
        throw XCTSkip("Station window qualification requires the simulator.")
        #endif
    }

    @MainActor
    func testOnboarding() {
        let app = launchStation(shellEnabled: true)
        captureBoth("onboarding", marker: "station.setup-mac", in: app)
        XCTAssertFalse(element("station.voice-dock.talk", in: app).isEnabled)
    }

    @MainActor
    func testFlagOffStation() {
        let app = launchStation(shellEnabled: false)
        XCTAssertFalse(element("station.listening-privacy-rail", in: app).exists)
        XCTAssertFalse(section("settings", in: app).exists)
        captureBoth("off", marker: "station.connection", in: app)
    }
}

#if STATION_UI_FIXTURES
@MainActor
extension ShellWindowStationScreenTests {
    func testSessionsDetailFollowsConfirmedDestination() {
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "destinations"])
        choose("sessions", in: app)
        let list = element("shell.sessions.list", in: stationWindow(in: app))
        let studio = sessionRow("ui-test-seed", in: list)
        let annex = sessionRow("annex", in: list)
        for (row, host) in [(studio, "Studio Mac"), (annex, "Annex Mac")] {
            waitUntilHittable(row)
            for detail in ["Workbench", host, "Terminal", "Online"] { assertRow(row, contains: detail) }
            assertRow(row, excludes: "Selected")
            if device != "iphone" { XCTAssertGreaterThan(row.frame.minX, section("sessions", in: app).frame.maxX) }
        }
        let rows = list.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "shell.sessions.row."))
        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(element("shell.sessions.placeholder", in: app).exists)

        activate(annex)
        assertConfirmed(host: "Annex Mac", on: destinationPicker(in: app))
        choose("sessions", in: app)
        assertRow(annex, contains: "Selected")
        assertRow(studio, excludes: "Selected")
        assertSidebar("Annex Mac", beside: [studio, annex], in: app)
        choose("station", in: app)
        let picker = destinationPicker(in: app)
        assertConfirmed(host: "Annex Mac", on: picker)
        activate(picker)
        activate(element("Studio Mac · Workbench", in: app))
        assertConfirmed(host: "Studio Mac", on: picker)
        choose("sessions", in: app)
        assertRow(studio, contains: "Selected")
        assertRow(annex, excludes: "Selected")
        assertSidebar("Studio Mac", beside: [studio, annex], in: app)
    }

    func testSessionsDetailShowsLastMessageOnlyOnItsHost() {
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "destinations",
                                                                "-seed-conversation", "4"])
        let picker = destinationPicker(in: app)
        XCTAssertTrue(element("station.choose-destination", in: app).waitForExistence(timeout: 8))
        activate(picker)
        activate(element("Studio Mac · Workbench", in: app))
        assertConfirmed(host: "Studio Mac", on: picker)
        choose("sessions", in: app)
        let list = element("shell.sessions.list", in: stationWindow(in: app))
        let studio = sessionRow("ui-test-seed", in: list)
        let annex = sessionRow("annex", in: list)
        assertRow(studio, contains: "Turn 4.")
        activate(annex)
        assertConfirmed(host: "Annex Mac", on: destinationPicker(in: app))
        choose("sessions", in: app)
        assertRow(annex, contains: "Selected")
        assertRow(studio, contains: "Last message · Today")
        assertRow(studio, contains: "Turn 4.")
        assertRow(annex, excludes: "Last message")
        assertRow(annex, excludes: "Turn 4.")
    }

    func testOpeningTheCurrentSessionAndCancellingASwitchPreserveAmbientAndTheReply() {
        let app = openSessionsWithAudio()
        let list = element("shell.sessions.list", in: stationWindow(in: app))
        let studio = sessionRow("ui-test-seed", in: list)
        assertRow(studio, contains: "Streaming room audio")
        activate(studio)
        assertConfirmed(host: "Studio Mac", on: destinationPicker(in: app))
        XCTAssertTrue(element("station.ambient-speaking", in: app).waitForExistence(timeout: 5))
        choose("sessions", in: app)
        let annex = sessionRow("annex", in: list)
        activate(annex)
        let message = "Ambient listening may stop, along with a reply it is playing."
        let warning = app.staticTexts.matching(containingText(message)).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        activateButton("Cancel", in: app.buttons)
        assertRow(studio, contains: "Selected")
        assertRow(studio, contains: "Streaming room audio")
        assertRow(annex, excludes: "Selected")
        choose("station", in: app)
        assertConfirmed(host: "Studio Mac", on: destinationPicker(in: app))
        XCTAssertTrue(element("station.ambient-speaking", in: app).waitForExistence(timeout: 5))
    }

    #if os(iOS) && targetEnvironment(simulator)
    func testConfirmedSwitchCompletesAfterSessionsDisappears() {
        let fixture = StationSessionSwitchFixture(id: UUID())
        let waiting = expectation(description: "Annex is holding the selection pong")
        var token: Int32 = 0
        let status = notify_register_dispatch(fixture.waiting, &token, .main) { _ in waiting.fulfill() }
        XCTAssertEqual(status, UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(token) }
        let app = openSessionsWithAudio([StationSessionSwitchFixture.argument, fixture.id.uuidString])
        let list = element("shell.sessions.list", in: stationWindow(in: app))
        let annex = sessionRow("annex", in: list)
        activate(annex)
        activateButton("Switch session", in: app.buttons)
        wait(for: [waiting], timeout: 5)
        choose("settings", in: app)
        waitUntilHittable(element("settings.listening.entry", in: app))
        XCTAssertFalse(list.exists)
        // Reopen Sessions before the pong so a completion from the old view could steal navigation.
        choose("sessions", in: app)
        waitUntilHittable(annex)
        assertRow(annex, excludes: "Selected")
        XCTAssertEqual(notify_post(fixture.release), UInt32(NOTIFY_STATUS_OK))
        assertRow(annex, contains: "Selected")
        choose("station", in: app)
        assertConfirmed(host: "Annex Mac", on: destinationPicker(in: app))
        let stopped = element("station.rail.listening-stop", in: app)
        XCTAssertTrue(stopped.waitForExistence(timeout: 8))
        XCTAssertTrue(stopped.label.localizedCaseInsensitiveContains("destination"))
    }
    #endif

    func openSessionsWithAudio(_ arguments: [String] = []) -> XCUIApplication {
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "sessionAudio",
                                                                "-seed-conversation", "4"] + arguments)
        activate(destinationPicker(in: app))
        activate(element("Studio Mac · Workbench", in: app))
        activate(element("station.listening-privacy-rail", in: app))
        XCTAssertTrue(element("station.ambient-speaking", in: app).waitForExistence(timeout: 8))
        choose("sessions", in: app)
        return app
    }

    func testSessionsDetailExplainsEmptyList() {
        let app = launchStation(shellEnabled: true)
        choose("sessions", in: app)
        let window = stationWindow(in: app)
        waitUntilHittable(element("shell.sessions.placeholder", in: window))
        let help = window.descendants(matching: .any).matching(
            containingText("Sessions appear when a connected Mac has a live target.")
        ).firstMatch
        waitUntilHittable(help)
        if device != "iphone" { XCTAssertGreaterThan(help.frame.minX, section("sessions", in: app).frame.maxX) }
        XCTAssertFalse(element("shell.sessions.list", in: window).exists)
    }

    func assertConfirmed(host: String, target: String = "Workbench", on picker: XCUIElement) {
        let confirmed = NSPredicate(format: "value == %@", "Destination: Mac \(host), Terminal \(target).")
        let changed = XCTNSPredicateExpectation(predicate: confirmed, object: picker)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 8), .completed)
    }

    func sessionRow(_ hostID: String, in list: XCUIElement) -> XCUIElement {
        list.buttons["shell.sessions.row.\(hostID)|tmux:ui-test-seed"]
    }

    private func assertSidebar(_ host: String, beside detailRows: [XCUIElement], in app: XCUIApplication) {
        guard device != "iphone" else { return }
        let window = stationWindow(in: app)
        let sidebar = window.descendants(matching: .any).matching(containingText("Selected · \(host)")).firstMatch
        waitUntilHittable(sidebar)
        // The list's accessibility frame can include the canvas behind the sidebar.
        let sidebarEdge = max(sidebar.frame.maxX, section("sessions", in: app).frame.maxX)
        for row in detailRows {
            waitUntilHittable(row)
            XCTAssertLessThan(sidebarEdge, row.frame.minX, row.identifier)
        }
    }

    private func containingText(_ text: String) -> NSPredicate {
        NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@", text, text, text)
    }
    func assertRow(_ row: XCUIElement, contains text: String) {
        let expectation = XCTNSPredicateExpectation(predicate: containingText(text), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 8), .completed, text)
    }
    private func assertRow(_ row: XCUIElement, excludes text: String) {
        XCTAssertTrue(row.exists)
        XCTAssertFalse(containingText(text).evaluate(with: row), text)
    }
}
#endif
