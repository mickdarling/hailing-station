import CoreImage
import HailCore
import XCTest

/// The real flag, station and navigation. The Mac test configuration has a separate bundle ID and preferences.
final class StationThemeScreenshotUITests: XCTestCase, ShellWindowUITestSupport {
    @MainActor
    func testStationAndEachShellSectionInBothAppearances() throws {
        #if os(iOS) && !targetEnvironment(simulator)
        throw XCTSkip("Station screenshots use simulators.")
        #else
        continueAfterFailure = true // Capture the remaining sections even if one detail is missing.
        let appearance = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = appearance }

        XCUIDevice.shared.appearance = .light
        let app = launchStation(shellEnabled: false)
        screen("station.connection", named: "station-off-light", in: app)
        XCTAssertFalse(section("devices", in: app).exists)
        try setShell(true, in: app)
        app.terminate()
        app.launchArguments = baseArguments
        try captureShellAppearances(in: app)
        app.launch()
        _ = destinationPicker(in: app)
        XCTAssertFalse(section("devices", in: app).exists)
        #endif
    }
}

private extension StationThemeScreenshotUITests {
    @MainActor
    func captureShellAppearances(in app: XCUIApplication) throws {
        for style in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = style
            app.launch()
            visitSections(in: app, appearance: style == .light ? "light" : "dark")
            if style == .dark { try setShell(false, in: app) }
            app.terminate()
        }
    }

    @MainActor
    func visitSections(in app: XCUIApplication, appearance: String) {
        let sections = [("station", "station.connection"), ("sessions", "shell.sessions.placeholder"),
                        ("devices", "station.devices.mac-setup"), ("settings", "station.settings.appearance")]
        for (name, identifier) in sections {
            let item = section(name, in: app)
            let attachment = "\(name)-\(appearance)"
            guard item.waitForExistence(timeout: 10), item.isHittable else {
                attachScreen("\(attachment)-missing-navigation", in: app)
                XCTFail("Cannot reach \(name)")
                continue
            }
            activate(item)
            screen(identifier, named: attachment, in: app)
        }
    }

    @MainActor
    func setShell(_ enabled: Bool, in app: XCUIApplication) throws {
        let all = app.descendants(matching: .any)
        let labs = enabled ? all["Labs"].firstMatch : all["station.settings.labs"].firstMatch
        try revealLabsControl(labs, in: app)
        activate(labs)
        #if os(macOS)
        let toggle = shellToggle(in: app)
        try revealLabsControl(toggle, in: app)
        activate(toggle)
        #else
        // A tap during deceleration can stop the scroll before the Labs link receives it.
        if !app.navigationBars["Labs"].waitForExistence(timeout: 3), labs.exists, labs.isHittable { activate(labs) }
        let toggle = shellToggle(in: app)
        try revealLabsControl(toggle, in: app)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        #endif
        XCTAssertTrue(all["station.redesign.shell.pending"].firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    func revealLabsControl(_ element: XCUIElement, in app: XCUIApplication) throws {
        let window = app.windows.firstMatch
        for _ in 0..<8 {
            let viewport = window.frame
            let frame = element.exists ? element.frame : .zero
            if element.exists && element.isHittable && frame.maxY < viewport.maxY - 45 { return }
            let horizontal = element.exists ? min(max((frame.midX - viewport.minX) / viewport.width, 0.1), 0.9) : 0.7
            #if os(macOS)
            let point = window.coordinate(withNormalizedOffset: CGVector(dx: horizontal, dy: 0.65))
            point.scroll(byDeltaX: 0, deltaY: -220)
            #else
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: horizontal, dy: 0.7))
            let end = window.coordinate(withNormalizedOffset: CGVector(dx: horizontal, dy: 0.35))
            start.press(forDuration: 0.01, thenDragTo: end)
            #endif
        }
        _ = try XCTUnwrap(element.exists && element.isHittable ? element : nil, "Cannot reach \(element)")
    }
}

extension StationThemeScreenshotUITests {
    @MainActor
    func testStationUsesElevatedSurfaceOnIPhoneAndMac() throws {
        #if STATION_UI_FIXTURES && (os(macOS) || targetEnvironment(simulator))
        #if os(iOS)
        try XCTSkipUnless(device == "iphone", "The regular-width iPad detail is tested separately.")
        let appearance: XCUIDevice.Appearance = .dark
        #else
        let appearance = XCUIDevice.shared.appearance
        #endif
        let app = launchStation(shellEnabled: true, arguments: ["-seed-station-screen", "offline"],
                                fixtureAppearance: appearance)
        waitUntilHittable(element("station.destination", in: app))
        let window = stationWindow(in: app)
        let screenshot = window.screenshot()
        let pixels = try StationSurfaceScreenshot(screenshot, window: window.frame,
                                                  appearance: appearance, name: device)
        add(XCTAttachment(screenshot: screenshot))
        try pixels.assertSurface(in: pixels.bodyRegion, role: StationSurfaceScreenshot.stationReferenceRole,
                                 label: "Station page body")
        #else
        throw XCTSkip("Requires the simulator or the isolated Mac shell fixture.")
        #endif
    }
}

@MainActor
struct StationSurfaceScreenshot {
    static let stationReferenceRole: StationTheme.Role = .elevatedSurface
    private static let renderer = CIContext()

    let window: CGRect
    let name: String
    private let appearance: XCUIDevice.Appearance
    private let image: CIImage
    private var scale: CGFloat { image.extent.width / window.width }

    var bodyRegion: CGRect {
        // The outer page margin is clear of rows, cards and controls.
        CGRect(x: window.maxX - 12, y: window.minY + window.height * 0.4,
               width: 6, height: window.height * 0.2)
    }

    init(_ screenshot: XCUIScreenshot, window: CGRect, appearance: XCUIDevice.Appearance, name: String) throws {
        // iPad landscape screenshots store portrait pixels with an orientation tag.
        image = try XCTUnwrap(CIImage(data: screenshot.pngRepresentation, options: [.applyOrientationProperty: true]))
        self.window = window
        self.appearance = appearance
        self.name = name
        XCTAssertEqual(image.extent.height / window.height, scale, accuracy: 0.01, name)
    }

    func assertSurface(in region: CGRect, role: StationTheme.Role, label: String, continuous: Bool = false) throws {
        let swatch = StationTheme.astra[role]
        let rgb = appearance == .dark ? swatch.dark : swatch.light
        let expected = (Int(rgb >> 16), Int((rgb >> 8) & 255), Int(rgb & 255))
        let rows = try matchingFractions(in: region) { red, green, blue in
            abs(Int(red) - expected.0) <= 2 && abs(Int(green) - expected.1) <= 2 && abs(Int(blue) - expected.2) <= 2
        }
        let message = "\(name) \(label) must match Astra's \(role)"
        XCTAssertGreaterThan(rows.reduce(0, +) / Double(rows.count), 0.9, message)
        if continuous {
            // Icons can cross the sample. A full mismatched row, even one pixel tall, cannot pass.
            XCTAssertGreaterThan(rows.min() ?? 0, 0.5, "\(message) on every row")
        }
    }

    // XCTest frames use points measured from the top. Core Image uses pixels measured from the bottom.
    func matchingFractions(in region: CGRect, pixelMatches: (UInt8, UInt8, UInt8) -> Bool) throws -> [Double] {
        let bounds = CGRect(x: (region.minX - window.minX) * scale, y: (window.maxY - region.maxY) * scale,
                            width: region.width * scale, height: region.height * scale).integral
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        let valid = width > 0 && height > 0 && image.extent.contains(bounds)
        _ = try XCTUnwrap(valid ? bounds : nil, "\(name) has an invalid sample \(bounds)")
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
