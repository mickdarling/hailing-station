#if os(iOS)
import HailCore
import MetricKit
import Observation
import UIKit

/// Owned for the lifetime of the iPhone/iPad app process; station windows only supply mode inputs.
@MainActor
final class AppPowerTelemetry: NSObject {
    static let shared: AppPowerTelemetry? = {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return nil }
        #if STATION_UI_FIXTURES && targetEnvironment(simulator)
        guard PowerSettingsFixture.requested == nil else { return nil }
        #endif
        let directory = URL.applicationSupportDirectory.appendingPathComponent("PowerTelemetry", isDirectory: true)
        return AppPowerTelemetry(directory: directory)
    }()

    let store: PowerTelemetryStore
    private let sampler: PowerSampler
    private let events: PowerSamplingEvents
    private let metrics: PowerMetricsSubscriber
    private let sources = StationPowerSources()
    private let mediaConnections = NSHashTable<HostConnectionStore>.weakObjects()
    private var periodicTask: Task<Void, Never>?
    private var privacyTimer: (deadline: Date, task: Task<Void, Never>)?
    private var mediaTimer: (deadline: ContinuousClock.Instant, task: Task<Void, Never>)?
    private var mediaExpiry = PowerMediaExpiry()

    private init(directory: URL) {
        let store = PowerTelemetryStore(directory: directory)
        self.store = store
        let sampler = PowerSampler(battery: DevicePowerBattery(), store: store)
        self.sampler = sampler
        events = PowerSamplingEvents(sampler: sampler)
        metrics = PowerMetricsSubscriber(store: store)
        super.init()

        // No station connection exists at process launch. Its live mode is observed as soon as it attaches.
        observeModes()
        store.pruneDailyMetrics()
        MXMetricManager.shared.add(metrics)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(enterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(enterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(clockChanged),
                           name: UIApplication.significantTimeChangeNotification, object: nil)
        periodicTask = Task { [weak self, sampler] in
            try? await sampler.runPeriodicSampling(continueAfterWriteFailure: true) {
                self?.currentModes(at: .now).mode ?? .privacy
            }
        }
    }

    func attach(_ connections: HostConnectionStore, selectedHost: @escaping @MainActor () -> HostEndpoint.Identifier?) {
        mediaConnections.add(connections)
        sources.stations[ObjectIdentifier(connections)] = StationPowerMode(
            connections: connections, selectedHost: selectedHost
        )
    }

    func detach(_ connections: HostConnectionStore) {
        sources.stations.removeValue(forKey: ObjectIdentifier(connections))
    }

    func selectionChanged() {
        sources.selectionRevision &+= 1
    }

    @objc private func enterBackground() {
        sampler.sample(.background, mode: currentModes(at: .now).mode)
    }

    @objc private func enterForeground() {
        let reading = currentModes(at: .now)
        sampler.sample(.foreground, mode: reading.mode)
        recordMode(reading)
    }

    @objc private func clockChanged() {
        privacyTimer?.task.cancel()
        privacyTimer = nil
        recordMode(currentModes(at: .now))
    }

    private func currentModes(at now: Date, mediaTimerFired: Bool = false)
        -> (mode: PowerMode, privacyExpiration: Date?) {
        // Keep observing each live store's notices across selection changes and temporary view detaches.
        let notices = Set(mediaConnections.allObjects.flatMap { connections in
            connections.mediaMode.compactMap { host, status -> PowerMediaExpiry.Notice? in
                guard let generation = connections.snapshots[host]?.connectionGeneration else { return nil }
                return PowerMediaExpiry.Notice(host: host, generation: generation, status: status)
            }
        })
        let instant = ContinuousClock.now
        armMediaTimer(mediaExpiry.nextDeadline(for: notices, wallNow: now, instant: instant,
                                             timerFired: mediaTimerFired))
        let readings = sources.stations.values.map { station -> (mode: PowerMode, privacyExpiration: Date?) in
            guard let connections = station.connections else { return (.privacy, nil) }
            return station.read(at: now, in: connections, mediaExpiry: mediaExpiry, instant: instant)
        }
        return (PowerSamplingEvents.processMode(stationModes: readings.map(\.mode)),
                readings.compactMap(\.privacyExpiration).min())
    }

    private func armMediaTimer(_ deadline: ContinuousClock.Instant?) {
        guard deadline != mediaTimer?.deadline else { return }
        mediaTimer?.task.cancel()
        mediaTimer = deadline.map { expiration in
            let task = Task { [weak self] in
                do {
                    try await Task.sleep(until: expiration, clock: .continuous)
                    try Task.checkCancellation()
                    guard let self else { return }
                    self.mediaTimer = nil
                    self.recordMode(self.currentModes(at: .now, mediaTimerFired: true))
                } catch {}
            }
            return (expiration, task)
        }
    }

    private func observeModes() {
        let reading = withObservationTracking {
            _ = sources.selectionRevision
            return currentModes(at: .now)
        } onChange: { [weak self] in
            // Observation fires before mutation. Re-read settled state on the main actor without a view update.
            Task { @MainActor in self?.observeModes() }
        }
        recordMode(reading)
    }

    private func recordMode(_ reading: (mode: PowerMode, privacyExpiration: Date?)) {
        let update = events.observeMode(reading.mode, expiration: reading.privacyExpiration,
                                        scheduledExpiration: privacyTimer?.deadline)
        guard case .replace(let deadline) = update.expiration else { return }
        privacyTimer?.task.cancel()
        privacyTimer = deadline.map { expiration in
            let task = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(expiration.timeIntervalSinceNow))
                    try Task.checkCancellation()
                    guard let self else { return }
                    self.privacyTimer = nil
                    self.recordMode(self.currentModes(at: .now))
                } catch {}
            }
            return (expiration, task)
        }
    }
}

@MainActor
@Observable
private final class StationPowerSources {
    var stations: [ObjectIdentifier: StationPowerMode] = [:]
    // The station owns the selection. Its SwiftUI change hook invalidates this read without mirroring the value.
    var selectionRevision = 0
}

@MainActor
private struct DevicePowerBattery: PowerBatteryReading {
    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    func readBattery() -> PowerBatteryStatus {
        let device = UIDevice.current
        let process = ProcessInfo.processInfo
        return PowerBatteryStatus(
            level: Double(device.batteryLevel), charging: chargingState(device.batteryState),
            lowPowerMode: process.isLowPowerModeEnabled, thermal: thermalState(process.thermalState)
        )
    }

    private func chargingState(_ state: UIDevice.BatteryState) -> PowerSample.ChargingState {
        switch state {
        case .unplugged: .unplugged
        case .charging: .charging
        case .full: .full
        case .unknown: .unknown
        @unknown default: .unknown
        }
    }

    private func thermalState(_ state: ProcessInfo.ThermalState) -> PowerSample.ThermalState {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .unknown
        }
    }
}
#endif
