import HailCore
import SwiftUI

/// Map the active stream or selected host's notices to a telemetry reading.
@MainActor
struct StationPowerMode {
    weak var connections: HostConnectionStore?
    let selectedHost: @MainActor () -> HostEndpoint.Identifier?

    static func read(
        at now: Date, ambientOn: Bool, ready: Bool, privacy: (notice: DuckModeStatus?, request: PrivacyRequest?),
        media: MediaModeStatus?
    ) -> (mode: PowerMode, expiration: Date?) {
        let status = PrivacySwitchStatus(ready: ready, duck: privacy.notice, requested: privacy.request, now: now)
        // A lapsed on notice can look off on the switch. Telemetry requires an explicit off notice.
        let confirmedOff = status.shown == .confirmedNotPrivate && privacy.notice?.on == false
        let mode = confirmedOff ? PowerMode.resolve(ambientOn: ambientOn, media: media, now: now) : .privacy
        let pendingTimeout = status.pending
            ? privacy.request?.at.addingTimeInterval(PrivacySwitchStatus.pendingTimeout)
            : nil
        let deadlines = [pendingTimeout, privacy.notice?.expires, media?.expires]
        return (mode, deadlines.compactMap { $0 }.filter { $0 > now }.min())
    }
}

extension View {
    func observingPower(
        _ connections: HostConnectionStore, selectedHost: Binding<HostEndpoint.Identifier?>
    ) -> some View {
        #if os(iOS)
        modifier(StationPowerObservation(connections: connections, selectedHost: selectedHost))
        #else
        self
        #endif
    }
}

#if os(iOS)
/// Attach the existing scene model and its selection binding to the process observer.
private struct StationPowerObservation: ViewModifier {
    let connections: HostConnectionStore
    @Binding var selectedHost: HostEndpoint.Identifier?

    func body(content: Content) -> some View {
        content
            .onAppear {
                let selection = $selectedHost
                AppPowerTelemetry.shared?.attach(connections) { selection.wrappedValue }
            }
            .onDisappear { AppPowerTelemetry.shared?.detach(connections) }
            .onChange(of: selectedHost) { _, _ in AppPowerTelemetry.shared?.selectionChanged() }
    }
}
#endif
