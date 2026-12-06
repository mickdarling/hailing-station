import HailCore
import SwiftUI

/// Map the active stream or selected host's notices to a telemetry reading.
@MainActor
struct StationPowerMode {
    struct Reading {
        let mode: PowerMode
        let privacyExpiration: Date?
        let mediaExpiration: Date?

        var expiration: Date? { [privacyExpiration, mediaExpiration].compactMap { $0 }.min() }
    }

    weak var connections: HostConnectionStore?
    let selectedHost: @MainActor () -> HostEndpoint.Identifier?

    static func canUseAmbientNotices(
        for binding: AmbientAudioBinding?, snapshot: HostConnectionSnapshot?, recoveryPending: Bool
    ) -> Bool {
        guard let binding, let snapshot else { return false }
        // Recovery owns Privacy reassertion without creating a local switch request.
        return snapshot.state == .ready && snapshot.connectionGeneration == binding.connectionGeneration
            && !recoveryPending
    }

    /// The store's current Media reading already applies snapshot expiry on its monotonic clock.
    static func read(
        at now: Date, ambientOn: Bool, ready: Bool, privacy: (notice: DuckModeStatus?, request: PrivacyRequest?),
        media: MediaModeStatus?
    ) -> Reading {
        // The station switch can stop showing a request while the store still awaits the host's notice.
        let confirmedOff = ready && privacy.request == nil && privacy.notice?.on == false
        let mode: PowerMode = switch (confirmedOff, ambientOn, media?.on == true) {
        case (false, _, _): .privacy
        case (true, false, _): .ambientOff
        case (true, true, true): .media
        case (true, true, false): .ambientOn
        }
        return Reading(mode: mode, privacyExpiration: privacy.notice?.expires.flatMap { $0 > now ? $0 : nil },
                       mediaExpiration: media?.expires.flatMap { $0 > now ? $0 : nil })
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
