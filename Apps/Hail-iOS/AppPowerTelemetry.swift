#if os(iOS)
import HailCore
import MetricKit
import UIKit

/// Owned for the lifetime of the iPhone/iPad app process; station windows only supply mode inputs.
@MainActor
final class AppPowerTelemetry: NSObject {
    static let shared: AppPowerTelemetry? = {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return nil }
        let directory = URL.applicationSupportDirectory.appendingPathComponent("PowerTelemetry", isDirectory: true)
        return AppPowerTelemetry(directory: directory)
    }()

    let store: PowerTelemetryStore
    private let sampler: PowerSampler
    private let events: PowerSamplingEvents
    private let metrics: PowerMetricsSubscriber
    private var periodicTask: Task<Void, Never>?
    private var privacyTimer: (deadline: Date, task: Task<Void, Never>)?
    private lazy var modeObserver = PowerModeObserver { [weak self] reading in
        self?.recordMode(reading)
    }

    private init(directory: URL) {
        let store = PowerTelemetryStore(directory: directory)
        self.store = store
        let sampler = PowerSampler(battery: DevicePowerBattery(), store: store)
        self.sampler = sampler
        events = PowerSamplingEvents(sampler: sampler)
        metrics = PowerMetricsSubscriber(store: store)
        super.init()

        // No station connection exists at process launch. Its live mode is observed as soon as it attaches.
        modeObserver.observeModes()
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
                self?.modeObserver.currentMode().mode ?? .privacy
            }
        }
    }

    func attach(_ connections: HostConnectionStore, selectedHost: @escaping @MainActor () -> HostEndpoint.Identifier?) {
        modeObserver.attach(connections, selectedHost: selectedHost)
    }

    func detach(_ connections: HostConnectionStore) {
        modeObserver.detach(connections)
    }

    func selectionChanged() {
        modeObserver.selectionChanged()
    }

    @objc private func enterBackground() {
        sampler.sample(.background, mode: modeObserver.currentMode().mode)
    }

    @objc private func enterForeground() {
        let reading = modeObserver.currentMode()
        sampler.sample(.foreground, mode: reading.mode)
        recordMode(reading)
    }

    @objc private func clockChanged() {
        privacyTimer?.task.cancel()
        privacyTimer = nil
        modeObserver.recordCurrentMode()
    }

    private func recordMode(_ reading: PowerModeObserver.Reading) {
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
                    self.modeObserver.recordCurrentMode()
                } catch {}
            }
            return (expiration, task)
        }
    }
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
