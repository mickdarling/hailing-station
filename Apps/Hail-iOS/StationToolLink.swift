import HailCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

enum ShellTool: Hashable, Sendable {
    case setup, listening, audio, privacy, voices, notifications, targets, advanced, labs, turnTaking
}

/// A link from the station to one of its tools (#1115).
///
/// Today it pushes the tool onto the station's stack, as before. In the redesign's navigation shell the station stays
/// mounted but hidden while another section shows, and anything pushed under it would be hidden with it, so there the
/// shell supplies `stationSectionOpener` and the link opens the tool's section instead: Devices for Mac Setup,
/// Settings for Audio, Labs and Turn-taking. Without an opener, nothing changes.
struct StationToolLink<Destination: View, Title: View>: View {
    /// The section that lists this tool in the shell.
    let section: StationSection
    @ViewBuilder let destination: () -> Destination
    @ViewBuilder let label: () -> Title
    @Environment(\.stationSectionOpener) private var opener

    var body: some View {
        if let opener {
            Button { opener.open(section) } label: { label() }
        } else {
            NavigationLink { destination() } label: { label() }
        }
    }
}

/// Opens a section of the redesign's navigation shell. It only asks the shell's owner to select a section.
@MainActor
final class StationSectionOpener {
    let open: (StationSection) -> Void

    init(_ open: @escaping (StationSection) -> Void) {
        self.open = open
    }
}

extension EnvironmentValues {
    #if os(macOS)
    /// The Mac detail stack's path. Tool rows append to it on a single click.
    @Entry var shellDetailPath: Binding<[ShellTool]> = .constant([])
    #endif

    /// Set only by the navigation shell, for the station page. Nil everywhere else, so links push as they always have.
    var stationSectionOpener: StationSectionOpener? {
        get { self[StationSectionOpenerKey.self] }
        set { self[StationSectionOpenerKey.self] = newValue }
    }
}

private struct StationSectionOpenerKey: EnvironmentKey {
    static let defaultValue: StationSectionOpener? = nil
}

/// The detail owns the same sidebar action at its root and on every pushed tool.
struct ShellSidebarToggle: ToolbarContent {
    let visible: Bool
    let toggle: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button(visible ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.left", action: toggle)
                .accessibilityIdentifier("shell.sidebar.toggle")
        }
    }
}

#if os(iOS)
enum ShellDetailRoute: Hashable {
    case tool(ShellTool)
    case appearance
}

extension EnvironmentValues {
    @Entry var shellSidebarToggle: ShellSidebarToggle?
}
#endif

struct ShellAppearanceEntry: View {
    @Environment(\.appearanceSettingsPresented) private var isPresented
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    var body: some View {
        #if os(iOS)
        if sizeClass == .compact || StationRedesignLaunch.idiom == .phone {
            NavigationLink(value: ShellDetailRoute.appearance) {
                Label("Appearance", systemImage: "textformat.size")
            }
            .accessibilityIdentifier("station.settings.appearance")
        } else { sheetButton }
        #else
        sheetButton
        #endif
    }

    private var sheetButton: some View {
        Button("Appearance", systemImage: "textformat.size") { isPresented.wrappedValue = true }
            .accessibilityIdentifier("station.settings.appearance")
    }
}

#if os(iOS)
struct PushedAppearanceSettings: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppearanceSettingsView().toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
    }
}

/// The slot starts below the iPad split view's Back and sidebar controls (#1148).
struct StationSlot: View {
    var body: some View {
        Color.clear
            .anchorPreference(key: StationSlotKey.self, value: .bounds) { $0 }
            .navigationTitle(StationSection.station.title)
            .accessibilityHidden(true)
    }
}

/// Keep Station mounted even when the split view no longer shows its detail slot.
struct StationSlotOverlay<Content: View>: View {
    let slot: Anchor<CGRect>?
    let content: Content

    var body: some View {
        GeometryReader { proxy in
            let frame = slot.map { proxy[$0] }
            let hidden = frame == nil
            content
                .environment(\.stationAccessibilityHidden, hidden)
                .frame(width: frame?.width ?? 0, height: frame?.height ?? 0)
                .position(x: frame?.midX ?? 0, y: frame?.midY ?? 0)
                .stationCollapsed(hidden)
                .onChange(of: hidden) { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
        }
        .allowsHitTesting(slot != nil)
    }
}

struct StationSlotKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}
#endif
