import HailCore
import XCTest

final class RegularWidthPadDetailSurfaceUITests: XCTestCase, ShellWindowUITestSupport {
    private static let markers: [StationSection: String] = [
        .station: "station.destination",
        .sessions: "shell.sessions.placeholder",
        .devices: "station.devices.mac-setup",
        .settings: "station.settings.appearance"
    ]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testPortraitEdgesHaveNoBlackBand() throws {
        try checkPages(in: .portrait, sections: [.station, .sessions]) { try $0.assertPaintedEdges() }
    }

    @MainActor
    func testLandscapeEdgesHaveNoBlackBand() throws {
        try checkPages(in: .landscapeLeft, sections: [.station, .sessions]) { try $0.assertPaintedEdges() }
    }

    @MainActor
    func testPortraitPagesAndTitleBarsMatchTheSurface() throws {
        try checkPages(in: .portrait) { try $0.assertSurface() }
    }

    @MainActor
    func testLandscapePagesAndTitleBarsMatchTheSurface() throws {
        try checkPages(in: .landscapeLeft) { try $0.assertSurface() }
    }

    @MainActor
    private func checkPages(
        in orientation: UIDeviceOrientation, sections: [StationSection] = StationSection.allCases + [.station],
        check: (PadDetailScreenshot) throws -> Void
    ) throws {
        let previousAppearance = XCUIDevice.shared.appearance
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = previousAppearance }
        let app = try launchRegularWidthPad(orientation: orientation)
        let sidebar = section("station", in: app)
        let toggle = app.buttons["shell.sidebar.toggle"].firstMatch
        let windowFrame = stationWindow(in: app).frame
        for (index, pageSection) in sections.enumerated() {
            section(pageSection.rawValue, in: app).tap()
            for shown in [true, false] {
                XCTAssertTrue(sidebar.wait(for: \.isHittable, toEqual: shown, timeout: 5))
                try assertPageContent(pageSection, in: app)
                let name = "\(orientation.isLandscape ? "landscape" : "portrait")-\(index)-\(pageSection.rawValue)"
                    + "-\(shown ? "shown" : "hidden")"
                let titleBar = app.navigationBars[pageSection.title].firstMatch
                XCTAssertTrue(titleBar.waitForExistence(timeout: 5), name)
                let window = stationWindow(in: app).frame
                let bar = titleBar.frame
                let detailStart = shown ? sidebar.frame.maxX : window.minX
                let screenshot = XCUIScreen.main.screenshot()
                let attachment = XCTAttachment(screenshot: screenshot)
                attachment.name = "ipad-\(name)"
                attachment.lifetime = .keepAlways
                add(attachment)
                let pixels = try StationSurfaceScreenshot(screenshot, window: window, appearance: .dark, name: name)
                try check(PadDetailScreenshot(pixels: pixels, bar: bar, detailStart: detailStart, section: pageSection))
                toggle.tap()
            }
            waitForSidebarRowInWindow(sidebar, window: windowFrame)
            XCTAssertTrue(sidebar.wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
        if sections.contains(.devices) { assertToolsOpen(in: app) }
    }

    @MainActor
    private func assertPageContent(_ page: StationSection, in app: XCUIApplication) throws {
        let identifier = try XCTUnwrap(Self.markers[page])
        let marker = element(identifier, in: app)
        switch page {
        case .station, .sessions:
            waitUntilHittable(marker)
        case .devices, .settings:
            XCTAssertTrue(marker.waitForExistence(timeout: 5))
            XCTAssertTrue(stationWindow(in: app).frame.contains(marker.frame))
        }
    }

    @MainActor
    private func assertToolsOpen(in app: XCUIApplication) {
        // Tap the actual labels to check interaction with UIKit's full-width list rows.
        choose("settings", in: app)
        let appearance = app.staticTexts["Appearance"].firstMatch
        appearance.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(element("appearance.settings", in: app).waitForExistence(timeout: 5))
        activateButton("Done", in: app.buttons)

        choose("devices", in: app)
        let setup = app.staticTexts["station.devices.mac-setup.title"].firstMatch
        setup.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(element("station.devices.setup-page", in: app).waitForExistence(timeout: 5))
    }
}

@MainActor
private struct PadDetailScreenshot {
    let pixels: StationSurfaceScreenshot
    let bar: CGRect
    let detailStart: CGFloat
    let section: StationSection

    private var detailWidth: CGFloat { pixels.window.maxX - detailStart }

    private var edges: [(String, CGRect)] {
        let window = pixels.window
        let x = detailStart + detailWidth * 0.72
        let width = detailWidth * 0.12
        return [
            ("top edge", CGRect(x: x, y: window.minY, width: width, height: max(18, bar.minY - window.minY))),
            ("bottom edge", CGRect(x: x, y: window.maxY - 20, width: width, height: 20))
        ]
    }

    func assertPaintedEdges() throws {
        XCTAssertGreaterThan(detailWidth, 0, pixels.name)
        XCTAssertGreaterThan(bar.height, 0, pixels.name)
        for (edge, region) in edges {
            let rows = try pixels.matchingFractions(in: region) { max($0, $1, $2) <= 16 }
            XCTAssertLessThan(rows.max() ?? 1, 0.5, "\(pixels.name) has a near-black row at the \(edge)")
        }
    }

    func assertSurface() throws {
        try assertPaintedEdges()
        let role: StationTheme.Role = section == .station ? StationSurfaceScreenshot.stationReferenceRole : .surface
        let title = CGRect(x: detailStart + detailWidth * 0.35, y: bar.minY + 4,
                           width: detailWidth * 0.45, height: bar.height - 8)
        for (label, region) in edges + [("title bar", title)] {
            try pixels.assertSurface(in: region, role: role, label: label, continuous: true)
        }
        try pixels.assertSurface(in: pixels.bodyRegion, role: role, label: "page body")
    }
}
