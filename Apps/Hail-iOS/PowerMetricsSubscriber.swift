#if os(iOS)
import HailCore
import MetricKit

final class PowerMetricsSubscriber: NSObject, MXMetricManagerSubscriber {
    private let store: PowerTelemetryStore

    init(store: PowerTelemetryStore) {
        self.store = store
    }

    // MetricKit calls on a background queue. Only metric payloads have a callback here.
    func didReceive(_ payloads: [MXMetricPayload]) {
        store.appendDailyMetrics(payloads.map(Self.summary(from:)))
    }

    private static func summary(from payload: MXMetricPayload) -> PowerDailyMetrics {
        let runtime = payload.applicationTimeMetrics
        let network = payload.networkTransferMetrics
        return PowerDailyMetrics(
            period: (start: payload.timeStampBegin, end: payload.timeStampEnd),
            cpuSeconds: payload.cpuMetrics?.cumulativeCPUTime.converted(to: .seconds).value,
            appSeconds: (foreground: runtime?.cumulativeForegroundTime.converted(to: .seconds).value,
                         background: runtime?.cumulativeBackgroundTime.converted(to: .seconds).value),
            backgroundAudioSeconds: runtime?.cumulativeBackgroundAudioTime.converted(to: .seconds).value,
            networkBytes: (
                cellular: (upload: network?.cumulativeCellularUpload.converted(to: .bytes).value,
                           download: network?.cumulativeCellularDownload.converted(to: .bytes).value),
                wifi: (upload: network?.cumulativeWifiUpload.converted(to: .bytes).value,
                       download: network?.cumulativeWifiDownload.converted(to: .bytes).value)
            )
        )
    }
}
#endif
