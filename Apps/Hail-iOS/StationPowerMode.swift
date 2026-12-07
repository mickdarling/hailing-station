import HailCore
import SwiftUI

/// Map the active stream or selected host's notices to a telemetry reading.
@MainActor
struct StationPowerMode {
    struct Reading {
        let mode: PowerMode
        let privacyExpiration: Date?
        let mediaDeadline: ContinuousClock.Instant?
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

    /// Both classification and timer scheduling use the same receipt-time deadline.
    static func read(
        at now: Date, instant: ContinuousClock.Instant, in connections: HostConnectionStore,
        host: HostEndpoint.Identifier, listening: (ambientOn: Bool, ready: Bool)
    ) -> Reading {
        // Reading the status also tracks every notice, including an identical refresh.
        let status = listening.ambientOn ? connections.mediaMode[host] : nil
        let deadline = listening.ambientOn ? connections.mediaDeadline(for: host) : nil
        let mediaOn = deadline.map { instant < $0 } ?? (status?.on == true)
        return read(
            at: now, ambientOn: listening.ambientOn, ready: listening.ready,
            privacy: (connections.duckMode[host], connections.privacyLocal[host]?.request),
            mediaOn: mediaOn, mediaDeadline: mediaOn ? deadline : nil
        )
    }

    static func read(
        at now: Date, ambientOn: Bool, ready: Bool, privacy: (notice: DuckModeStatus?, request: PrivacyRequest?),
        mediaOn: Bool, mediaDeadline: ContinuousClock.Instant? = nil
    ) -> Reading {
        // The station switch can stop showing a request while the store still awaits the host's notice.
        let confirmedOff = ready && privacy.request == nil && privacy.notice?.on == false
        let mode: PowerMode = switch (confirmedOff, ambientOn, mediaOn) {
        case (false, _, _): .privacy
        case (true, false, _): .ambientOff
        case (true, true, true): .media
        case (true, true, false): .ambientOn
        }
        return Reading(mode: mode, privacyExpiration: privacy.notice?.expires.flatMap { $0 > now ? $0 : nil },
                       mediaDeadline: mediaDeadline)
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
