public import Foundation

/// Translates the first resolved app mode and later observations into sampler events.
@MainActor
public final class PowerSamplingEvents {
    public enum ExpirationUpdate: Equatable, Sendable {
        case unchanged
        case replace(Date?)
    }

    private let sampler: PowerSampler
    private var observedMode: PowerMode?

    public init(sampler: PowerSampler) {
        self.sampler = sampler
    }

    /// One reading describes the process. When several station windows exist, Privacy takes precedence.
    public static func processMode(stationModes: [PowerMode]) -> PowerMode {
        if stationModes.isEmpty || stationModes.contains(.privacy) { return .privacy }
        if stationModes.contains(.media) { return .media }
        if stationModes.contains(.ambientOn) { return .ambientOn }
        return .ambientOff
    }

    @discardableResult
    public func observeMode(
        _ mode: PowerMode, expiration: Date? = nil, scheduledExpiration: Date? = nil
    ) -> (sample: Task<Void, any Error>?, expiration: ExpirationUpdate) {
        let modeChanged = mode != observedMode
        observedMode = mode
        let sample = modeChanged || sampler.canRetryLaunch ? sampler.observeMode(mode) : nil
        return (sample, expiration == scheduledExpiration ? .unchanged : .replace(expiration))
    }
}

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

    /// Read the active stream's notices, or the selected host's Privacy state when listening has stopped.
    func read(at now: Date, instant: ContinuousClock.Instant) -> Reading {
        guard let connections else { return Reading(mode: .privacy, privacyExpiration: nil, mediaExpiry: nil) }
        let controller = connections.ambientController
        let ambientOn = controller?.isOn == true
        let binding = controller?.binding
        let host = ambientOn ? binding?.hostID : selectedHost()
        guard let host else { return Reading(mode: .privacy, privacyExpiration: nil, mediaExpiry: nil) }
        return Self.read(
            at: now, instant: instant, in: connections, host: host,
            listening: Listening(ambientOn: ambientOn, binding: binding,
                                 recoveryPending: controller?.reconnect.isPending != false)
        )
    }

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
