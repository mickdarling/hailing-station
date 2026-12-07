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

/// Anchor an advertised expiry to the monotonic clock at first observation.
public struct PowerMediaExpiry {
    public struct Notice: Hashable, Sendable {
        let host: HostEndpoint.Identifier
        let generation: UUID
        let reason: String?
        let expires: Date

        public init?(host: HostEndpoint.Identifier, generation: UUID, status: MediaModeStatus) {
            guard status.on, let expires = status.expires else { return nil }
            self.host = host
            self.generation = generation
            reason = status.reason
            self.expires = expires
        }
    }

    private struct Check {
        let expiresAt: ContinuousClock.Instant
        var next: ContinuousClock.Instant?

        init(expiresAt: ContinuousClock.Instant) {
            self.expiresAt = expiresAt
            next = expiresAt
        }

        mutating func timerFired(at instant: ContinuousClock.Instant) {
            guard let next, next <= instant else { return }
            // Keep one bounded recheck for the store's independently timed snapshot expiry.
            self.next = next == expiresAt ? instant + .seconds(1) : nil
        }
    }

    private var checks: [Notice: Check] = [:]

    public init() {}

    public mutating func nextDeadline(
        for notices: Set<Notice>, wallNow: Date, instant: ContinuousClock.Instant, timerFired: Bool = false
    ) -> ContinuousClock.Instant? {
        checks = checks.filter { notices.contains($0.key) }
        for notice in notices {
            if checks[notice] == nil {
                let remaining = max(0, notice.expires.timeIntervalSince(wallNow))
                checks[notice] = Check(expiresAt: instant + .seconds(remaining))
            } else if timerFired {
                checks[notice]?.timerFired(at: instant)
            }
        }
        return checks.values.compactMap(\.next).min()
    }

    /// The store expires snapshots itself. A live notice can remain On after its deadline without an Off frame.
    public func activeStatus(
        _ status: MediaModeStatus, host: HostEndpoint.Identifier, generation: UUID, at instant: ContinuousClock.Instant
    ) -> MediaModeStatus? {
        guard let notice = Notice(host: host, generation: generation, status: status),
              let check = checks[notice], check.expiresAt <= instant else { return status }
        return nil
    }
}
