import HailCore
import SwiftUI

/// Map the active stream or selected host's notices to a telemetry reading.
@MainActor
struct StationPowerMode {
    struct Reading {
        let mode: PowerMode
        let privacyExpiration: Date?
        let mediaExpiry: PowerMediaExpiry.Deadline?
    }

    struct Listening {
        let ambientOn: Bool
        let binding: AmbientAudioBinding?
        let recoveryPending: Bool
    }

    weak var connections: HostConnectionStore?
    let selectedHost: @MainActor () -> HostEndpoint.Identifier?

    private static func canUseAmbientNotices(
        for binding: AmbientAudioBinding?, snapshot: HostConnectionSnapshot?, recoveryPending: Bool
    ) -> Bool {
        guard let binding, let snapshot else { return false }
        // Recovery owns Privacy reassertion without creating a local switch request.
        return snapshot.state == .ready && snapshot.id == binding.hostID
            && snapshot.connectionGeneration == binding.connectionGeneration
            && !recoveryPending
    }

    /// Both classification and timer scheduling use the same receipt-time deadline.
    static func read(
        at now: Date, instant: ContinuousClock.Instant, in connections: HostConnectionStore,
        host: HostEndpoint.Identifier, listening: Listening
    ) -> Reading {
        let snapshot = connections.snapshots[host]
        let ready = listening.ambientOn ? canUseAmbientNotices(
            for: listening.binding, snapshot: snapshot, recoveryPending: listening.recoveryPending
        ) : snapshot?.state == .ready
        let mediaBinding = listening.ambientOn && ready ? listening.binding : nil
        // Reading the status also tracks every notice, including an identical refresh.
        let status = mediaBinding.flatMap { connections.mediaMode[$0.hostID] }
        let expiry = mediaBinding.flatMap { binding in
            connections.mediaDeadline(for: binding.hostID).map {
                PowerMediaExpiry.Deadline(binding: binding, instant: $0)
            }
        }
        let mediaOn = expiry.map { instant < $0.instant } ?? (status?.on == true)
        return read(
            at: now, ambientOn: listening.ambientOn, ready: ready,
            privacy: (connections.duckMode[host], connections.privacyLocal[host]?.request),
            mediaOn: mediaOn, mediaExpiry: expiry
        )
    }

    static func read(
        at now: Date, ambientOn: Bool, ready: Bool, privacy: (notice: DuckModeStatus?, request: PrivacyRequest?),
        mediaOn: Bool, mediaExpiry: PowerMediaExpiry.Deadline? = nil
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
                       mediaExpiry: mediaExpiry)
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
