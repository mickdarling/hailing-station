import CoreImage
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
        check: (DetailScreenshot) throws -> Void
    ) throws {
        let previousAppearance = XCUIDevice.shared.appearance
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = previousAppearance }
        let app = try launchRegularWidthPad(orientation: orientation)
        let sidebar = section("station", in: app)
        let toggle = app.buttons["shell.sidebar.toggle"].firstMatch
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
                try check(DetailScreenshot(screenshot, window: window, bar: bar, detailStart: detailStart, name: name))
                toggle.tap()
            }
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
        let setup = app.buttons["station.devices.mac-setup"].staticTexts["Mac Setup"].firstMatch
        setup.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(element("station.devices.setup-page", in: app).waitForExistence(timeout: 5))
    }
}

@MainActor
private struct DetailScreenshot {
    let image: CIImage
    let window: CGRect
    let bar: CGRect
    let detailStart: CGFloat
    let name: String

    private static let renderer = CIContext()
    private var scale: CGFloat { image.extent.width / window.width }
    private var detailWidth: CGFloat { window.maxX - detailStart }

    init(_ screenshot: XCUIScreenshot, window: CGRect, bar: CGRect, detailStart: CGFloat, name: String) throws {
        // iPad landscape screenshots store portrait pixels with an orientation tag.
        image = try XCTUnwrap(CIImage(data: screenshot.pngRepresentation, options: [.applyOrientationProperty: true]))
        self.window = window
        self.bar = bar
        self.detailStart = detailStart
        self.name = name
        XCTAssertEqual(image.extent.height / window.height, scale, accuracy: 0.01, name)
        XCTAssertGreaterThan(detailWidth, 0, name)
        XCTAssertGreaterThan(bar.height, 0, name)
    }

    private var edges: [(String, CGRect)] {
        let x = detailStart + detailWidth * 0.72
        let width = detailWidth * 0.12
        return [
            ("top edge", CGRect(x: x, y: window.minY, width: width, height: 18)),
            ("bottom edge", CGRect(x: x, y: window.maxY - 20, width: width, height: 20))
        ]
    }

    func assertPaintedEdges() throws {
        for (edge, region) in edges {
            let rows = try matchingFractions(in: region) { max($0, $1, $2) <= 16 }
            XCTAssertLessThan(rows.max() ?? 1, 0.5, "\(name) has a near-black row at the \(edge)")
        }
    }

    func assertSurface() throws {
        let regions = edges + [
            ("title bar", CGRect(x: detailStart + detailWidth * 0.35, y: bar.minY + 4,
                                 width: detailWidth * 0.45, height: bar.height - 8)),
            ("page body", CGRect(x: window.maxX - 12, y: window.minY + window.height * 0.4,
                                 width: 6, height: window.height * 0.2))
        ]
        let swatch = StationTheme.astra[.surface].dark
        let expected = (Int(swatch >> 16), Int((swatch >> 8) & 255), Int(swatch & 255))
        for (label, region) in regions {
            let rows = try matchingFractions(in: region) { red, green, blue in
                abs(Int(red) - expected.0) <= 2 && abs(Int(green) - expected.1) <= 2
                    && abs(Int(blue) - expected.2) <= 2
            }
            XCTAssertGreaterThan(rows.reduce(0, +) / Double(rows.count), 0.9,
                                 "\(name) \(label) must match Astra's page surface")
        }
    }

    // XCTest frames use points measured from the top. Core Image uses pixels measured from the bottom.
    private func matchingFractions(in region: CGRect, pixelMatches: (UInt8, UInt8, UInt8) -> Bool)
        throws -> [Double] {
        let bounds = CGRect(x: (region.minX - window.minX) * scale, y: (window.maxY - region.maxY) * scale,
                            width: region.width * scale, height: region.height * scale).integral
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        XCTAssertTrue(image.extent.contains(bounds), "\(name) has an off-screen sample \(bounds)")
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        Self.renderer.render(image, toBitmap: &rgba, rowBytes: width * 4,
                             bounds: bounds, format: .RGBA8, colorSpace: colorSpace)
        return (0..<height).map { row in
            var matches = 0
            for column in 0..<width {
                let index = (row * width + column) * 4
                if pixelMatches(rgba[index], rgba[index + 1], rgba[index + 2]) { matches += 1 }
            }
            return Double(matches) / Double(width)
        }
    }
}
