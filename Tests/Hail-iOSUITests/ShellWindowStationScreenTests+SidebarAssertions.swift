import XCTest

#if STATION_UI_FIXTURES
@MainActor
extension ShellWindowStationScreenTests {
    func assertSidebar(_ host: String, beside detailRows: [XCUIElement], in app: XCUIApplication) {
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
}
#endif
