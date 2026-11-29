import XCTest

#if STATION_UI_FIXTURES
@MainActor
extension ShellWindowStationScreenTests {
    func assertSidebar(_ host: String, beside detailRows: [XCUIElement], in app: XCUIApplication,
                       logEdges: Bool = false) {
        guard device != "iphone" else { return }
        let window = stationWindow(in: app)
        let sidebar = window.descendants(matching: .any).matching(containingText("Selected · \(host)")).firstMatch
        waitUntilHittable(sidebar)
        let selectedFrame = sidebar.frame
        let sectionFrame = section("sessions", in: app).frame
        let oldEdge = max(selectedFrame.maxX, sectionFrame.maxX)
        #if os(iOS)
        let column = element("fixture.sidebar-column", in: window)
        XCTAssertTrue(column.waitForExistence(timeout: 5))
        let columnFrame = column.frame
        XCTAssertGreaterThan(columnFrame.width, 0)
        let sidebarEdge = columnFrame.maxX
        if logEdges {
            let edges = "old_edge=\(oldEdge) new_edge=\(sidebarEdge)"
            let frames = "selected=\(selectedFrame) section=\(sectionFrame) column=\(columnFrame)"
            XCTContext.runActivity(named: "Sidebar geometry \(edges) \(frames)") { _ in }
        }
        XCTAssertGreaterThanOrEqual(sidebarEdge, oldEdge)
        #endif
        for row in detailRows {
            waitUntilHittable(row)
            #if os(iOS)
            XCTAssertGreaterThanOrEqual(row.frame.minX, sidebarEdge, row.identifier)
            #else
            XCTAssertLessThan(oldEdge, row.frame.minX, row.identifier)
            #endif
        }
    }
}
#endif
