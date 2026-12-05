public import Foundation

/// Translates the first resolved app mode and later observations into sampler events.
@MainActor
public final class PowerSamplingEvents {
    private let sampler: PowerSampler
    private var observedMode: PowerMode?
    private var expiration: Date?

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
        _ mode: PowerMode, expiration: Date? = nil
    ) -> (sample: Task<Void, any Error>?, expirationChanged: Bool) {
        let modeChanged = mode != observedMode
        let expirationChanged = expiration != self.expiration
        observedMode = mode
        self.expiration = expiration
        let sample = modeChanged || sampler.canRetryLaunch ? sampler.observeMode(mode) : nil
        return (sample, expirationChanged)
    }
}
