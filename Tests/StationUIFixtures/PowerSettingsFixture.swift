#if os(iOS) && STATION_UI_FIXTURES && targetEnvironment(simulator)
import HailCore
import SwiftUI

/// An inert settings scene with synthetic archives and an app-private pasteboard.
struct PowerSettingsFixture: View {
    static let requested: Self? = ProcessInfo.processInfo.arguments.contains("-seed-power-settings") ? Self() : nil

    let store = PowerTelemetryStore(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true))
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let pasteboard = UIPasteboard.withUniqueName()

    @State private var ready = false
    @State private var seedFailed = false
    @State private var clipboard = "Unread"

    var body: some View {
        if ready {
            VStack {
                NavigationStack {
                    Form {
                        NavigationLink("Advanced and diagnostics") {
                            AdvancedSettingsView(
                                diagnosticsEnabled: false, bufferedEvents: 0, collectingHostName: nil,
                                buildInfo: StationBuildInfo(), send: { _ in }, tools: { EmptyView() }
                            )
                        }
                        .accessibilityIdentifier("settings.advanced.entry")
                    }
                    .navigationTitle("Settings")
                }
                Button("Read test clipboard") {
                    // Preserve newlines across the accessibility transport used by XCTest.
                    clipboard = pasteboard.string.map { Data($0.utf8).base64EncodedString() } ?? "Empty"
                }
                .font(.caption)
                .accessibilityIdentifier("fixture.power.read-clipboard")
                .accessibilityValue(Text(clipboard))
            }
        } else if seedFailed {
            Text("Couldn’t seed power data.")
        } else {
            ProgressView().task {
                do {
                    try await seed()
                    ready = true
                } catch {
                    seedFailed = true
                }
            }
        }
    }

    private func seed() async throws {
        let samples = [
            sample(offset: -12_600, mode: .ambientOn, level: 0.90),
            sample(offset: -9_000, mode: .ambientOff, level: 0.84),
            sample(offset: -5_400, mode: .media, level: 0.83),
            sample(offset: -3_600, mode: .privacy, level: 0.81),
            sample(offset: 0, mode: .privacy, level: 0.79)
        ]
        for sample in samples {
            try await store.append(sample, now: now).value
        }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let metrics = PowerDailyMetrics(
            period: (calendar.date(byAdding: .day, value: -1, to: today), today),
            cpuSeconds: 150, backgroundAudioSeconds: 5_400,
            networkBytes: (cellular: (250_000, 750_000), wifi: (1_500_000, 2_000_000))
        )
        try await store.appendDailyMetrics([metrics], now: now).value
    }

    private func sample(offset: TimeInterval, mode: PowerMode, level: Double) -> PowerSample {
        let battery = PowerBatteryStatus(level: level, charging: .unplugged, lowPowerMode: false, thermal: .nominal)
        return PowerSample(timestamp: now.addingTimeInterval(offset), mode: mode, battery: battery, trigger: .periodic)
    }
}
#endif
