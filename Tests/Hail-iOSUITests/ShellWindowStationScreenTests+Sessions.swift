#if STATION_UI_FIXTURES && os(iOS) && targetEnvironment(simulator)
import XCTest
import notify

@MainActor
extension ShellWindowStationScreenTests {
    func testConfirmedSwitchUsesLiveTargetAfterDisplayNameRefresh() {
        let fixture = StationAnnexRenameFixture(id: UUID())
        let refreshed = expectation(description: "Annex reconnected with its renamed target")
        let token = observeSelectionEvent(fixture.refreshed, fulfilling: refreshed)
        defer { notify_cancel(token) }

        let app = openSessionsWithAudio([StationAnnexRenameFixture.argument, fixture.id.uuidString])
        let list = element("shell.sessions.list", in: stationWindow(in: app))
        let annex = sessionRow("annex", in: list)
        assertRow(annex, contains: "Workbench")
        activate(annex)
        let confirmation = app.buttons["Switch session"]
        waitUntilHittable(confirmation)

        XCTAssertEqual(notify_post(fixture.refresh), UInt32(NOTIFY_STATUS_OK))
        wait(for: [refreshed], timeout: 5)
        activate(confirmation)

        assertConfirmed(host: "Annex Mac", target: StationAnnexRenameFixture.targetName, on: destinationPicker(in: app))
    }

    func testNewSessionsRowSupersedesSelectionWaitingForPong() {
        let fixture = StationSessionSwitchFixture(id: UUID())
        let waiting = expectation(description: "Annex is holding the selection pong")
        let pongSent = expectation(description: "Annex sent the held selection pong")
        let waitingToken = observeSelectionEvent(fixture.waiting, fulfilling: waiting)
        let pongSentToken = observeSelectionEvent(fixture.pongSent, fulfilling: pongSent)
        defer {
            notify_cancel(waitingToken)
            notify_cancel(pongSentToken)
        }
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "destinations",
                                                                StationSessionSwitchFixture.argument,
                                                                fixture.id.uuidString])
        choose("sessions", in: app)
        let list = element("shell.sessions.list", in: stationWindow(in: app))
        activate(sessionRow("annex", in: list))
        wait(for: [waiting], timeout: 5)

        activate(sessionRow("ui-test-seed", in: list))
        let picker = destinationPicker(in: app)
        // Studio must start and confirm its selection while Annex is still waiting.
        assertConfirmed(host: "Studio Mac", on: picker)

        XCTAssertEqual(notify_post(fixture.release), UInt32(NOTIFY_STATUS_OK))
        wait(for: [pongSent], timeout: 5)
        assertConfirmed(host: "Studio Mac", on: picker)
    }

    private func observeSelectionEvent(_ name: String, fulfilling event: XCTestExpectation) -> Int32 {
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, .main) { _ in event.fulfill() }
        XCTAssertEqual(status, UInt32(NOTIFY_STATUS_OK))
        return token
    }
}
#endif
