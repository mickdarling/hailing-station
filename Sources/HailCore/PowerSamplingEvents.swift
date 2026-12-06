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

/// Schedules reads of the store without using the advertised wall time to decide the mode.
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

    private enum Check {
        case initial(ContinuousClock.Instant)
        case retry(ContinuousClock.Instant)
        case finished

        var deadline: ContinuousClock.Instant? {
            switch self {
            case .initial(let deadline), .retry(let deadline): deadline
            case .finished: nil
            }
        }
    }

    private var checks: [Notice: Check] = [:]

    public init() {}

    public mutating func nextDeadline(
        for notices: Set<Notice>, wallNow: Date, instant: ContinuousClock.Instant, timerFired: Bool = false
    ) -> ContinuousClock.Instant? {
        checks = checks.filter { notices.contains($0.key) }
        for notice in notices {
            switch checks[notice] {
            case nil:
                let remaining = max(0, notice.expires.timeIntervalSince(wallNow))
                checks[notice] = .initial(instant + .seconds(remaining))
            case .initial(let deadline) where timerFired && deadline <= instant:
                // The store can still report Media if our estimate led its deadline. Give it one more read.
                checks[notice] = .retry(instant + .seconds(1))
            case .retry(let deadline) where timerFired && deadline <= instant:
                checks[notice] = .finished
            default: break
            }
        }
        return checks.values.compactMap(\.deadline).min()
    }
}
