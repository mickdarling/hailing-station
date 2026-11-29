#if os(iOS) && STATION_UI_FIXTURES && targetEnvironment(simulator)
import SwiftUI

struct StationSidebarFixture: View {
    @State private var mount = UUID()

    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("-measure-sidebar-state") {
            Color.clear.frame(width: 1, height: 1).accessibilityElement()
                .accessibilityLabel("Sidebar view state")
                .accessibilityValue(mount.uuidString)
                .accessibilityIdentifier("fixture.sidebar-state")
        }
        if ProcessInfo.processInfo.arguments.contains("-measure-sidebar-column") {
            // The overlay spans the same primary column width as the sidebar background.
            Color.clear.frame(maxWidth: .infinity).frame(height: 1).accessibilityElement()
                .accessibilityLabel("Sidebar column")
                .accessibilityIdentifier("fixture.sidebar-column")
        }
    }
}
#endif
