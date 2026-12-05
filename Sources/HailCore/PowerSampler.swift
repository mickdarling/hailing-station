public import Foundation

/// Own one sampler for the app process. The lifecycle owner supplies events and runs periodic sampling while the app
/// can execute, including during background execution. The wall clock dates records; elapsed time sets the cadence.
@MainActor
public final class PowerSampler {
    public static let periodicInterval: Duration = .seconds(15 * 60)
    private static let duplicateWindow: Duration = .seconds(2)

    private struct RecordedSample {
        let mode: PowerMode
        let at: ContinuousClock.Instant
        let timestamp: Date

        func clockChanged(at next: ContinuousClock.Instant, timestamp nextTimestamp: Date) -> Bool {
            let wallSeconds = nextTimestamp.timeIntervalSince(timestamp)
            let elapsed = at.duration(to: next).components
            let elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            // Wall and monotonic readings are taken separately. Allow for their sampling skew.
            return wallSeconds < 0 || abs(wallSeconds - elapsedSeconds) > 1
        }
    }

    private let battery: any PowerBatteryReading
    private let store: PowerTelemetryStore
    private let now: @MainActor () -> Date
    private let instant: @MainActor () -> ContinuousClock.Instant
    private let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    private var periodicBaseline: ContinuousClock.Instant?
    private var lastRecorded: RecordedSample?
    private var lastLifecycle: (trigger: PowerSample.Trigger, at: ContinuousClock.Instant)?
    private var recordedLaunch = false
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
        if trigger == .launch, recordedLaunch { return }
        let at = instant()
        if trigger == .periodic, let baseline = periodicBaseline,
           baseline.duration(to: at) < Self.periodicInterval { return }
        let sameMode = lastRecorded?.mode == mode
        if trigger == .modeChange, sameMode { return }

        var lifecycle = sameMode ? lastLifecycle : nil
        switch trigger {
        case .launch, .background, .foreground:
            if let last = lifecycle, last.trigger == trigger,
               (.zero..<Self.duplicateWindow).contains(last.at.duration(to: at)) { return }
            lifecycle = (trigger, at)
        case .modeChange, .periodic: break
        }

        let timestamp = now()
        let sample = PowerSample(timestamp: timestamp, mode: mode, battery: battery.readBattery(), trigger: trigger)
        let startsNewTimeline = lastRecorded?.clockChanged(at: at, timestamp: timestamp) ?? true
        do {
            try store.append(sample, now: timestamp, startsNewTimeline: startsNewTimeline)
        } catch {
            // The missing sample may have been a mode boundary.
            lastRecorded = nil
            lastLifecycle = nil
            throw error
        }
        if trigger == .launch { recordedLaunch = true }
        lastRecorded = RecordedSample(mode: mode, at: at, timestamp: timestamp)
        lastLifecycle = lifecycle
        if periodicBaseline == nil || trigger == .periodic { periodicBaseline = at }
    }

    /// Run in an app-owned task. Cancel that task to stop; after suspension, record once when execution resumes.
    public func runPeriodicSampling(
        continueAfterWriteFailure: Bool = false, mode: @MainActor () -> PowerMode
    ) async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        if periodicBaseline == nil { periodicBaseline = instant() }
        while let baseline = periodicBaseline {
            try await sleepUntil(baseline.advanced(by: Self.periodicInterval))
            try Task.checkCancellation()
            do {
                try sample(.periodic, mode: mode())
            } catch where continueAfterWriteFailure {
                // Keep the full cadence when a write fails, including while protected storage is unavailable.
                periodicBaseline = instant()
            }
        }
    }
}
