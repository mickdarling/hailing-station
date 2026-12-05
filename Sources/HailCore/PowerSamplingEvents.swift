/// Translates the first resolved app mode and later observations into sampler events.
@MainActor
public final class PowerSamplingEvents {
    private let sampler: PowerSampler
    private var hasStarted = false

    public init(sampler: PowerSampler) {
        self.sampler = sampler
    }

    /// One reading describes the process. When several station windows exist, Privacy takes precedence.
    public static func processMode(stationModes: [PowerMode]) -> PowerMode {
        if stationModes.contains(.privacy) { return .privacy }
        if stationModes.contains(.media) { return .media }
        if stationModes.contains(.ambientOn) { return .ambientOn }
        return .ambientOff
    }

    public func observeMode(_ mode: PowerMode) {
        let trigger: PowerSample.Trigger = hasStarted ? .modeChange : .launch
        hasStarted = true
        try? sampler.sample(trigger, mode: mode)
    }
}
