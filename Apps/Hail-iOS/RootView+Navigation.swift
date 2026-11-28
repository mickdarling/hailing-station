import HailCore
import SwiftUI
#if os(macOS)
import AppKit
typealias TranscriptPlatformFont = NSFont
#else
import UIKit
typealias TranscriptPlatformFont = UIFont
#endif

/// Read once per process so rebuilding the root after a Labs toggle cannot replace a running capture (#1115).
@MainActor
enum StationRedesignLaunch {
    static let flags: StationRedesignFlags = {
        let defaults = UserDefaults.standard
        let arguments = ProcessInfo.processInfo.arguments
        let reset = arguments.contains("-reset-station-state")
        if reset {
            for step in StationRedesignStep.allCases { defaults.removeObject(forKey: step.key) }
        }
        #if DEBUG
        let key = StationRedesignStep.shell.key
        if arguments.contains("-seed-classic-shell") {
            if reset {
                // The isolated station starts classic and can change its saved choice in Labs.
                defaults.set(false, forKey: key)
            } else {
                // Configured-device fixtures keep their saved settings. This override ends with the process.
                var domain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                domain[key] = false
                defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            }
        } else if reset, arguments.contains("-seed-navigation-shell") {
            defaults.set(true, forKey: key)
        }
        #endif
        return StationRedesignFlags { defaults.object(forKey: $0) }
    }()

    /// The device family, fixed for the life of the app, never the window width.
    static var idiom: StationNavigationIdiom {
        #if os(macOS)
        .mac
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
        #endif
    }
}

extension StationRootView {
    /// The launch flag selects the themed shell. Both branches share the same owners on `RootView`.
    @ViewBuilder
    var stationRoot: some View {
        if StationRedesignLaunch.flags.isOn(.shell) {
            let confirmed = destination
            StationNavigationShell(
                state: navigation, idiom: StationRedesignLaunch.idiom, session: confirmed?.stationLabel,
                send: { navigation.apply($0) },
                detail: { stationSection($0, confirmed: confirmed) },
                inspector: { EmptyView() },
                dock: { _ in EmptyView() }
            )
            .environment(\.stationTheme, .astra)
        } else {
            NavigationStack { content.modifier(ClassicTranscriptSizing()) }
        }
    }

    /// Each tool keeps its own back navigation and uses the scene’s existing owners.
    @ViewBuilder
    private func stationSection(_ section: StationSection, confirmed: Destination?) -> some View {
        switch section {
        case .station:
            // The station's tool links can only select their section, keeping pushes out of the hidden station.
            content.modifier(ClassicTranscriptSizing())
                .environment(\.stationSectionOpener, StationSectionOpener { navigation.apply(.select($0)) })
        case .sessions:
            StationSessionsDetail(destinations: availableDestinations, confirmed: confirmed,
                                  listening: confirmedListeningActivity, conversation: connections.conversation,
                                  select: select)
                .navigationTitle(section.title)
        case .devices:
            #if os(macOS)
            ConnectivityLabView(store: connections, endpointsChanged: persist, showsDevicesPage: true)
            #else
            ShellToolList(section: section, destination: shellTool)
            #endif
        case .settings:
            ShellToolList(section: section, destination: shellTool)
        }
    }

    @ViewBuilder
    private func shellTool(_ tool: ShellTool) -> some View {
        switch tool {
        case .setup:
            ConnectivityLabView(store: connections, endpointsChanged: persist)
                .accessibilityIdentifier("station.devices.setup-page")
        case .listening: listeningSettingsOverview
        case .audio: audioSettingsOverview
        case .privacy: privacySettingsOverview
        case .voices: voicesSettingsOverview
        case .notifications: notificationSettingsOverview
        case .targets: targetsSettingsOverview
        case .advanced: advancedSettingsOverview
        case .labs: CaptureSafeLabsView(audioSession: audioRoutes, playback: playback)
        case .turnTaking: ReplySegmentToolsView(playback: playback, gate: echoGuard.segmentOnsetGate)
        }
    }
}

private struct ShellToolList<Destination: View>: View {
    let section: StationSection
    @ViewBuilder let destination: (ShellTool) -> Destination
    #if os(macOS)
    @Environment(\.shellDetailPath) private var path
    #else
    @Environment(\.shellSidebarToggle) private var sidebarToggle
    #endif

    var body: some View {
        List {
            if section == .devices {
                row(.setup, "Mac Setup", "network", "station.devices.mac-setup")
            } else {
                ShellAppearanceEntry()
                    .listRowBackground(StationRowSurface())
                row(.listening, "Listening and attention", "ear", "settings.listening.entry")
                row(.audio, "Audio", "waveform", "station.settings.audio")
                row(.privacy, "Privacy", "hand.raised", "station.settings.privacy")
                row(.voices, "Voices and replies", "quote.bubble", "settings.voices.entry")
                row(.notifications, "Notifications and updates", "bell", "settings.notifications.entry")
                row(.targets, "Targets", "scope", "settings.targets.entry")
                row(.advanced, "Advanced and diagnostics", "gearshape", "settings.advanced.entry")
                row(.labs, "Labs", "wrench.and.screwdriver", "station.settings.labs")
                row(.turnTaking, "Turn-taking", "pause.circle", "station.settings.turn-taking")
            }
        }
        .navigationTitle(section.title)
        #if os(macOS)
        .navigationDestination(for: ShellTool.self) { tool in
            switch tool {
            case .setup, .advanced, .labs: destination(tool) // Already scrollable.
            case .listening, .audio, .privacy, .voices, .notifications, .targets, .turnTaking:
                // A non-scrolling Mac Form can size the entire split view taller than its window.
                ScrollView { destination(tool) }
            }
        }
        #else
        .navigationDestination(for: ShellDetailRoute.self) { route in
            switch route {
            case .tool(let tool):
                destination(tool).toolbar { if let sidebarToggle { sidebarToggle } }
            case .appearance:
                PushedAppearanceSettings()
            }
        }
        #endif
    }

    @ViewBuilder
    private func row(_ tool: ShellTool, _ title: LocalizedStringKey, _ symbol: String, _ identifier: String)
        -> some View {
        #if os(macOS)
        let label = Label(title, systemImage: symbol)
        let link = Button { path.wrappedValue.append(tool) } label: {
            label.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #else
        let link = NavigationLink(value: ShellDetailRoute.tool(tool)) {
            // UIKit exposes the title as a separate child of the actionable row.
            Label { Text(title).accessibilityIdentifier("\(identifier).title") } icon: { Image(systemName: symbol) }
        }
        #endif
        link.accessibilityIdentifier(identifier).listRowBackground(StationRowSurface())
    }
}

extension EnvironmentValues {
    func transcriptFont(_ base: Font, style: TranscriptPlatformFont.TextStyle, scale: CGFloat? = nil,
                        formatted: (Font) -> Font = { $0 }) -> Font {
        let scale = scale ?? classicTranscriptScale
        guard scale != 1 else { return formatted(base) }
        if #available(iOS 26, macOS 26, *) { return formatted(base).scaled(by: scale) }
        #if os(macOS)
        let native = NSFont.preferredFont(forTextStyle: style, options: [:])
        #else
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let native = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        #endif
        return formatted(Font(CTFontCreateCopyWithAttributes(native as CTFont, native.pointSize * scale, nil, nil)))
    }
    var classicNoticeFont: Font { transcriptFont(.footnote, style: .footnote) }
    var classicPasteFont: Font { transcriptFont(.callout, style: .callout) { $0.monospaced() } }
    var classicMessageFont: Font? { classicTranscriptScale == 1 ? nil : transcriptFont(.body, style: .body) }
}

extension Text {
    func classicTranscriptFont(_ override: Font?) -> Text { override.map { font($0) } ?? self }
}
