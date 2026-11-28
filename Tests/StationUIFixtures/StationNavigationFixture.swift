#if os(iOS) && STATION_UI_FIXTURES && targetEnvironment(simulator)
import SwiftUI

/// Observable view-local state within the sidebar for the regular-width section switching test.
struct StationSidebarStateFixture: View {
    @State private var mount = UUID()

    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("-measure-sidebar-state") {
            Color.clear.frame(width: 1, height: 1).accessibilityElement()
                .accessibilityLabel("Sidebar view state")
                .accessibilityValue(mount.uuidString)
                .accessibilityIdentifier("fixture.sidebar-state")
        }
    }
}
#endif
