// swiftlint:disable file_length
import HailCore
import SwiftUI
#if os(macOS)
import HailAEC3Canceller
import Synchronization
#endif
#if os(macOS) && DEBUG
import AppKit
import Combine
#endif

@main
struct HailApp: App {
    @State private var appearance: ConversationAppearancePreferences
    #if os(macOS)
    /// Shared by the station window and the menu-bar extra (#266).
    @State private var menuStatus = StationMenuStatus()
    static let makeEchoCanceller: @Sendable () -> (any LiveFrameEchoCanceller)? = {
        var registry = EchoCancellerRegistry()
        AEC3EchoCanceller.register(in: &registry)
        let factories = Mutex(registry)
        return {
            factories.withLock { registry in
                guard case .implementation(.frames(let frames)) = registry.resolve(platform: .mac, route: .roomSpeaker)
                else { return nil }
                return frames as? any LiveFrameEchoCanceller
            }
        }
    }()
    #endif

    init() {
        _appearance = State(initialValue: Self.makeAppearancePreferences())
        #if os(iOS) && STATION_UI_FIXTURES && targetEnvironment(simulator)
        if PowerSettingsFixture.requested == nil { _ = AppPowerTelemetry.shared }
        #elseif os(iOS)
        _ = AppPowerTelemetry.shared
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        // One station per Mac: a second window would open a second connection and a second reply player (#266).
        Window("Hailing Station", id: MacMenuBar.windowID) {
            stationWindow
                .environment(menuStatus)
                .environment(appearance)
                .frame(minWidth: 760, minHeight: 620)
                #if DEBUG
                .background {
                    // Only Debug-ShellUITests uses this bundle identifier.
                    if Bundle.main.bundleIdentifier == "com.mickdarling.Hail-macOS-shell-tests" {
                        ShellTestWindowPlacement()
                    }
                }
                #endif
        }
        .windowResizability(.contentMinSize)
        .commands { shellCommands }
        MenuBarExtra("Hailing Station", systemImage: MacMenuBar.symbol(for: menuStatus)) {
            MacMenuBarContent(status: menuStatus)
        }
        Settings {
            TabView {
                Tab("Appearance", systemImage: "paintbrush") {
                    AppearanceSettingsView().environment(appearance)
                }
                Tab("Listening", systemImage: "ear") {
                    MacListeningSettings()
                }
            }
            .frame(minWidth: 560, minHeight: 520)
        }
        #else
        WindowGroup {
            #if STATION_UI_FIXTURES && targetEnvironment(simulator)
            if let fixture = PowerSettingsFixture.requested { fixture } else {
                stationWindow.environment(appearance).modifier(StationFixtureAppearance(
                    isFixture: Self.displaySeedName != nil || StationScreenSeed.requested != nil))
            }
            #else
            stationWindow.environment(appearance)
            #endif
        }
        .commands { shellCommands }
        #endif
    }

    #if STATION_UI_FIXTURES
    private static let displaySeedName = StationDisplaySeedLaunch.name(
        in: ProcessInfo.processInfo.arguments, bundleID: Bundle.main.bundleIdentifier,
        shellEnabled: StationRedesignLaunch.flags.isOn(.shell))
    #endif

    @CommandsBuilder private var shellCommands: some Commands {
        if StationRedesignLaunch.flags.isOn(.shell), StationRedesignLaunch.idiom != .phone {
            SidebarCommands()
        }
    }

    private var stationWindow: some View {
        stationContent.modifier(AppearanceSettingsPresentation())
    }

    @ViewBuilder
    private var stationContent: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-appearance-preview") {
            // An inert, synthetic settings scene for UI tests and screenshots. No station/audio resources exist.
            if ProcessInfo.processInfo.arguments.contains("-appearance-entry-preview") {
                AppearanceEntryPreview()
            } else {
                NavigationStack { AppearanceSettingsView() }
            }
        } else {
            #if STATION_UI_FIXTURES
            if let name = Self.displaySeedName {
                if let state = StationTranscriptSeed(rawValue: name) {
                    StationDisplayFixture(state: state)
                } else {
                    Text("Unknown station display fixture")
                }
            } else if let seed = StationScreenSeed.requested {
                RootView(makeResources: seed.resources)
            } else {
                RootView()
            }
            #else
            RootView()
            #endif
        }
        #else
        RootView()
        #endif
    }

    private static func makeAppearancePreferences() -> ConversationAppearancePreferences {
        #if STATION_UI_FIXTURES
        if Self.displaySeedName != nil {
            let suite = "hailing-station.transcript-ui"
            guard let defaults = UserDefaults(suiteName: suite) else {
                preconditionFailure("Could not open isolated transcript preferences")
            }
            defaults.removePersistentDomain(forName: suite)
            return ConversationAppearancePreferences(defaults: defaults)
        }
        #endif
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-appearance-preview") {
            let suite = "hailing-station.appearance-ui-preview"
            guard let defaults = UserDefaults(suiteName: suite) else {
                preconditionFailure("Could not open isolated appearance preview preferences")
            }
            if ProcessInfo.processInfo.arguments.contains("-reset-appearance-preview") {
                defaults.removePersistentDomain(forName: suite)
            }
            return ConversationAppearancePreferences(defaults: defaults)
        }
        #endif
        return ConversationAppearancePreferences()
    }
}

#if os(macOS)
private struct MacListeningSettings: View {
    @State private var echoCancellation = MacAmbientEchoPreference.shared.isEnabled

    var body: some View {
        Form {
            Toggle("Echo cancellation during replies", isOn: Binding(
                get: { echoCancellation },
                set: {
                    MacAmbientEchoPreference.shared.setEnabled($0)
                    echoCancellation = $0
                }
            ))
            .accessibilityIdentifier("settings.listening.echoCancellation")
            Text("Lets you speak while a reply plays through your Mac’s built-in speakers.")
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}
#endif

#if os(macOS) && DEBUG
private struct ShellTestWindowPlacement: NSViewRepresentable {
    func makeNSView(context: Context) -> PlacementView { PlacementView() }
    func updateNSView(_ view: PlacementView, context: Context) {}

    final class PlacementView: NSView {
        private var firstKey: AnyCancellable?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            firstKey = nil
            guard let window, let value = ProcessInfo.processInfo.environment["SHELL_UI_TEST_WINDOW_FRAME"] else {
                return
            }
            let frame = NSRectFromString(value)
            // Set the actual station window's frame after AppKit has restored or positioned it.
            if window.isKeyWindow {
                window.setFrame(frame, display: true)
            } else {
                firstKey = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)
                    .first()
                    .sink { [weak window] _ in window?.setFrame(frame, display: true) }
            }
        }
    }
}
#endif

#if DEBUG
/// Replaces an outer layout branch under the real window-owned settings presenter; no station resources exist.
private struct AppearanceEntryPreview: View {
    @Environment(ConversationAppearancePreferences.self) private var appearance
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if appearance.previewAlternateLayout {
                ScrollView { tools }
            } else {
                tools
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("appearance.example-tools")
        .environment(\.dynamicTypeSize,
                     ProcessInfo.processInfo.arguments.contains("-appearance-dense-example") ? .xSmall : typeSize)
    }

    private var tools: some View {
        AppearanceSettingsEntry {
            ViewThatFits(in: .horizontal) {
                HStack { ForEach(0..<6) { _ in Text("Example tool").frame(width: 120) } }
                VStack { ForEach(0..<6) { _ in Text("Example tool").frame(height: 30) } }
            }
        }
        .padding()
    }
}
#endif
