public import Foundation
import Observation

/// Re-reads station stores on changes and at Media expiry, even without a view update.
@MainActor
public final class PowerModeObserver {
    public struct Reading {
        public let mode: PowerMode
        public let privacyExpiration: Date?
    }

    @MainActor
    @Observable
    fileprivate final class Sources {
        var stations: [ObjectIdentifier: StationPowerMode] = [:]
        // The station owns selection. Its change hook invalidates this read without mirroring the value.
        var selectionRevision = 0
    }

    private let sources = Sources()
    private let now: @MainActor () -> Date
    private let instant: @MainActor () -> ContinuousClock.Instant
    private let record: @MainActor (Reading) -> Void
    let mediaTimer: PowerMediaExpiry

    public init(
        now: @escaping @MainActor () -> Date = { .now },
        instant: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, clock: .continuous)
        },
        record: @escaping @MainActor (Reading) -> Void
    ) {
        self.now = now
        self.instant = instant
        self.record = record
        mediaTimer = PowerMediaExpiry(sleep: sleep)
    }

    public func attach(
        _ connections: HostConnectionStore, selectedHost: @escaping @MainActor () -> HostEndpoint.Identifier?
    ) {
        sources.stations[ObjectIdentifier(connections)] = StationPowerMode(
            connections: connections, selectedHost: selectedHost
        )
    }

    public func detach(_ connections: HostConnectionStore) {
        sources.stations.removeValue(forKey: ObjectIdentifier(connections))
    }

    public func selectionChanged() {
        sources.selectionRevision &+= 1
    }

    public func currentMode() -> Reading {
        refresh().reading
    }

    public func recordCurrentMode() {
        record(currentMode())
    }

    public func observeModes() {
        let reading = withObservationTracking {
            _ = sources.selectionRevision
            return currentMode()
        } onChange: { [weak self] in
            // Observation fires before mutation. Re-read settled state on the main actor.
            Task { @MainActor in self?.observeModes() }
        }
        record(reading)
    }

    private func refresh() -> (reading: Reading, deadlines: [PowerMediaExpiry.Deadline]) {
        let date = now()
        let instant = instant()
        let readings = sources.stations.values.map { $0.read(at: date, instant: instant) }
        let deadlines = readings.compactMap(\.mediaExpiry)
        mediaTimer.update(deadlines, at: instant) { [weak self] expired in
            guard let self else { return }
            let current = self.refresh()
            // The connection can change before its observation task runs.
            if current.deadlines.contains(expired) { self.record(current.reading) }
        }
        let reading = Reading(mode: PowerSamplingEvents.processMode(stationModes: readings.map(\.mode)),
                              privacyExpiration: readings.compactMap(\.privacyExpiration).min())
        return (reading, deadlines)
    }
}

/// Schedules the next power telemetry read from a live binding's monotonic Media deadline.
@MainActor
final class PowerMediaExpiry {
    struct Deadline: Equatable, Sendable {
        let binding: AmbientAudioBinding
        let instant: ContinuousClock.Instant
    }

    typealias Sleep = @MainActor (ContinuousClock.Instant) async throws -> Void

    private let sleep: Sleep
    private(set) var armed: (deadline: Deadline, task: Task<Void, Never>)?

    init(sleep: @escaping Sleep = { try await Task.sleep(until: $0, clock: .continuous) }) {
        self.sleep = sleep
    }

    func update(
        _ deadlines: [Deadline], at instant: ContinuousClock.Instant,
        onWake: @escaping @MainActor (Deadline) -> Void
    ) {
        let next = deadlines.filter { $0.instant > instant }.min { $0.instant < $1.instant }
        // Keep an armed binding when several windows have the same earliest deadline.
        if let armed, armed.deadline.instant == next?.instant, deadlines.contains(armed.deadline) { return }
        armed?.task.cancel()
        armed = next.map { deadline in
            let task = Task { [weak self, sleep] in
                do {
                    try await sleep(deadline.instant)
                    try Task.checkCancellation()
                    guard let self else { return }
                    self.armed = nil
                    onWake(deadline)
                } catch {}
            }
            return (deadline, task)
        }
    }
}
