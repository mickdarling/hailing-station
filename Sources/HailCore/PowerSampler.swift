public import Foundation

/// Own one sampler for the app process. The lifecycle owner supplies events and runs periodic sampling while the app
/// can execute, including during background execution. The wall clock dates records; elapsed time sets the cadence.
@MainActor
public final class PowerSampler {
    public static let periodicInterval: Duration = .seconds(15 * 60)
    private static let duplicateWindow: Duration = .seconds(2)

    private struct LifecycleEvent {
        let trigger: PowerSample.Trigger
        let mode: PowerMode
        let at: ContinuousClock.Instant
    }

    private let battery: any PowerBatteryReading
    private let store: PowerTelemetryStore
    private let now: @MainActor () -> Date
    private let instant: @MainActor () -> ContinuousClock.Instant
    private let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    private var periodicBaseline: ContinuousClock.Instant?
    private var modeAtLastChange: PowerMode?
    private var lastLifecycle: LifecycleEvent?
    private var running = false

    public init(
        battery: any PowerBatteryReading, store: PowerTelemetryStore,
        now: @escaping @MainActor () -> Date = { .now },
        instant: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, clock: .continuous)
        }
    ) {
        self.battery = battery
        self.store = store
        self.now = now
        self.instant = instant
        self.sleepUntil = sleepUntil
    }

    public func sample(_ trigger: PowerSample.Trigger, mode: PowerMode) throws {
        let at = instant()
        if trigger == .periodic, let baseline = periodicBaseline,
           baseline.duration(to: at) < Self.periodicInterval { return }
        if trigger == .modeChange, modeAtLastChange == mode { return }
        if let last = lastLifecycle, last.trigger == trigger, last.mode == mode,
           last.at.duration(to: at) < Self.duplicateWindow { return }

        let timestamp = now()
        let sample = PowerSample(timestamp: timestamp, mode: mode, battery: battery.readBattery(), trigger: trigger)
        try store.append(sample, now: timestamp)
        if modeAtLastChange == nil || trigger == .modeChange { modeAtLastChange = mode }
        if periodicBaseline == nil || trigger == .periodic { periodicBaseline = at }
        switch trigger {
        case .launch, .background, .foreground:
            lastLifecycle = LifecycleEvent(trigger: trigger, mode: mode, at: at)
        case .modeChange, .periodic: break
        }
    }

    /// Run in an app-owned task. Cancel that task to stop; after suspension, record once when execution resumes.
    public func runPeriodicSampling(mode: @MainActor () -> PowerMode) async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        if periodicBaseline == nil { periodicBaseline = instant() }
        while let baseline = periodicBaseline {
            try await sleepUntil(baseline.advanced(by: Self.periodicInterval))
            try Task.checkCancellation()
            try sample(.periodic, mode: mode())
        }
    }
}
