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

    private enum Trigger {
        case event(PowerSample.Trigger)
        case observation

        func resolve(recordedLaunch: Bool) -> PowerSample.Trigger {
            guard recordedLaunch else { return .launch }
            switch self {
            case .event(let trigger): return trigger
            case .observation: return .modeChange
            }
        }
    }

    private struct Reading {
        let trigger: Trigger
        let at: ContinuousClock.Instant
        let timestamp: Date
        let mode: PowerMode
        let battery: PowerBatteryStatus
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
    private var pendingSamples = 0
    private var pendingObservations = 0

    var canRetryLaunch: Bool { !recordedLaunch && pendingObservations == 0 }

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

    @discardableResult
    public func sample(_ trigger: PowerSample.Trigger, mode: PowerMode) -> Task<Void, any Error>? {
        enqueue(.event(trigger), mode: mode)
    }

    func observeMode(_ mode: PowerMode) -> Task<Void, any Error>? {
        enqueue(.observation, mode: mode)
    }

    private func enqueue(_ reason: Trigger, mode: PowerMode) -> Task<Void, any Error>? {
        let at = instant()
        let trigger = reason.resolve(recordedLaunch: recordedLaunch)
        // A pending write can change the deduplication inputs. Check again at the head of the archive queue.
        guard pendingSamples > 0 || shouldRecord(trigger, mode: mode, at: at) else { return nil }
        let reading = Reading(trigger: reason, at: at, timestamp: now(), mode: mode, battery: battery.readBattery())
        pendingSamples += 1
        if case .observation = reason { pendingObservations += 1 }
        return store.enqueue { archive in
            try await self.record(reading, in: archive)
        }
    }

    private func shouldRecord(_ trigger: PowerSample.Trigger, mode: PowerMode, at: ContinuousClock.Instant) -> Bool {
        if trigger == .launch, recordedLaunch { return false }
        if trigger == .periodic, let baseline = periodicBaseline,
           baseline.duration(to: at) < Self.periodicInterval { return false }
        if lastRecorded?.mode == mode {
            if trigger == .modeChange { return false }
            if let lastLifecycle, lastLifecycle.trigger == trigger,
               (.zero..<Self.duplicateWindow).contains(lastLifecycle.at.duration(to: at)) { return false }
        }
        return true
    }

    private func record(_ reading: Reading, in archive: PowerTelemetryArchive) async throws {
        defer {
            pendingSamples -= 1
            if case .observation = reading.trigger { pendingObservations -= 1 }
        }
        let trigger = reading.trigger.resolve(recordedLaunch: recordedLaunch)
        let (mode, at, timestamp) = (reading.mode, reading.at, reading.timestamp)
        guard shouldRecord(trigger, mode: mode, at: at) else { return }
        let sample = PowerSample(timestamp: timestamp, mode: mode, battery: reading.battery, trigger: trigger)
        do {
            let startsNewTimeline = lastRecorded?.clockChanged(at: at, timestamp: timestamp) ?? true
            try await archive.append(sample, now: timestamp, startsNewTimeline: startsNewTimeline)
        } catch {
            // The missing sample may have been a mode boundary.
            lastRecorded = nil
            lastLifecycle = nil
            throw error
        }
        if trigger == .launch { recordedLaunch = true }
        if lastRecorded?.mode != mode { lastLifecycle = nil }
        switch trigger {
        case .launch, .background, .foreground: lastLifecycle = (trigger, at)
        case .modeChange, .periodic: break
        }
        lastRecorded = RecordedSample(mode: mode, at: at, timestamp: timestamp)
        if periodicBaseline == nil || trigger == .periodic { periodicBaseline = at }
    }

    /// Run in an app-owned task. Cancel that task to stop; after suspension, record once when execution resumes.
    public func runPeriodicSampling(
        continueAfterWriteFailure: Bool = false, mode: @MainActor () -> PowerMode
    ) async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        var next = (periodicBaseline ?? instant()).advanced(by: Self.periodicInterval)
        while true {
            try await sleepUntil(next)
            try Task.checkCancellation()
            let write = sample(.periodic, mode: mode())
            let prune = store.pruneDailyMetrics(now: now())
            _ = await prune.result
            do {
                try await write?.value
                next = (periodicBaseline ?? instant()).advanced(by: Self.periodicInterval)
            } catch where continueAfterWriteFailure {
                // Keep the full cadence when a write fails, including while protected storage is unavailable.
                next = instant().advanced(by: Self.periodicInterval)
            }
        }
    }
}
