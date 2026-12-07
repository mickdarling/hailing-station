#if os(iOS)
import HailCore
import SwiftUI
import UniformTypeIdentifiers

/// Shown only where the app owns an iPhone or iPad telemetry store.
struct PowerSettingsEntry: View {
    var body: some View {
        #if STATION_UI_FIXTURES && targetEnvironment(simulator)
        if let fixture = PowerSettingsFixture.requested {
            entry(store: fixture.store, referenceDate: fixture.now, pasteboard: fixture.pasteboard)
        } else {
            deviceEntry
        }
        #else
        deviceEntry
        #endif
    }

    @ViewBuilder private var deviceEntry: some View {
        if let store = AppPowerTelemetry.shared?.store {
            entry(store: store)
        }
    }

    private func entry(
        store: PowerTelemetryStore, referenceDate: Date? = nil, pasteboard: UIPasteboard? = nil
    ) -> some View {
        Section {
            NavigationLink("Power") {
                PowerSettingsView(store: store, referenceDate: referenceDate, pasteboard: pasteboard)
            }
            .accessibilityIdentifier("settings.power.entry")
        }
    }
}

private struct PowerSettingsView: View {
    let store: PowerTelemetryStore
    let referenceDate: Date?
    let pasteboard: UIPasteboard?

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var snapshot: PowerScreenSnapshot?
    @State private var loadFailed = false
    @State private var confirmingClear = false
    @State private var clearing = false
    @State private var clearFailed = false
    @State private var readRevision = 0

    var body: some View {
        Form {
            if let snapshot {
                batterySection(snapshot)
                dailySection(snapshot.yesterday)
            } else if loadFailed {
                Text("Couldn’t read power data.")
            } else {
                ProgressView("Loading power data")
            }
            actions
        }
        .navigationTitle("Power")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !clearing { await refresh() }
        }
        .alert("Clear power data?", isPresented: $confirmingClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive, action: clear)
        } message: {
            Text("This deletes the saved battery and MetricKit data on this device.")
        }
        .alert("Couldn’t clear power data", isPresented: $clearFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func batterySection(_ snapshot: PowerScreenSnapshot) -> some View {
        Section("Battery per hour · Last 7 days") {
            ForEach(snapshot.rollup.estimates, id: \.mode) { estimate in
                let title = switch estimate.mode {
                case .ambientOn: "Ambient On"
                case .ambientOff: "Ambient Off"
                case .media: "Media"
                case .privacy: "Privacy"
                }
                valueRow(title, snapshot.rate(for: estimate), missing: "Not enough unplugged time yet",
                         id: estimate.mode.rawValue)
            }
        }
    }

    private func dailySection(_ daily: PowerScreenSnapshot.Daily?) -> some View {
        Section("Yesterday’s MetricKit summary") {
            if let daily {
                valueRow("Background audio", daily.backgroundAudio, id: "background-audio")
                valueRow("CPU", daily.cpu, id: "cpu")
                valueRow("Network", daily.network, id: "network")
            } else {
                Text("No summary has arrived yet.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.power.no-daily-summary")
            }
        }
    }

    private var actions: some View {
        Section {
            Button("Copy summary", action: copy)
                .disabled(snapshot == nil || clearing)
                .accessibilityIdentifier("settings.power.copy")
            Button("Clear power data", role: .destructive) { confirmingClear = true }
                .disabled(clearing)
                .accessibilityIdentifier("settings.power.clear")
        }
    }

    private func valueRow(
        _ title: String, _ value: PowerScreenSnapshot.Value?, missing: String = "Not available", id: String
    ) -> some View {
        let label = Text(title).accessibilityHidden(true)
        let measurement = Text(value?.text ?? missing).foregroundStyle(.secondary)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(value?.spoken ?? missing))
            .accessibilityIdentifier("settings.power.\(id).measurement")
        let stacked = VStack(alignment: .leading, spacing: 4) {
            label
            measurement
        }
        return Group {
            if typeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        label.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 12)
                        measurement.fixedSize(horizontal: true, vertical: false)
                    }
                    stacked
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.power.\(id)")
    }

    private func refresh() async {
        let revision = readRevision
        do {
            let loaded = try await store.loadScreen(now: referenceDate ?? .now).value
            guard !Task.isCancelled, revision == readRevision else { return }
            snapshot = loaded
            loadFailed = false
        } catch {
            guard !Task.isCancelled, revision == readRevision else { return }
            snapshot = nil
            loadFailed = true
        }
    }

    private func clear() {
        clearing = true
        readRevision += 1
        let removal = store.clear()
        Task {
            do {
                try await removal.value
                snapshot = nil
            } catch {
                clearFailed = true
            }
            await refresh()
            clearing = false
        }
    }

    private func copy() {
        guard let snapshot, !clearing else { return }
        (pasteboard ?? .general).setItems(
            [[UTType.plainText.identifier: PowerSummaryText.render(snapshot.rollup)]], options: [.localOnly: true]
        )
    }
}
#endif
