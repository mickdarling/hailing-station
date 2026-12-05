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
        for payload in payloads {
            try? store.appendDailyMetrics(Self.summary(from: payload))
        }
    }

    private static func summary(from payload: MXMetricPayload) -> PowerDailyMetrics {
        var input = PowerDailyMetrics.Input()
        input.periodStart = payload.timeStampBegin
        input.periodEnd = payload.timeStampEnd
        input.cpuSeconds = payload.cpuMetrics?.cumulativeCPUTime.converted(to: .seconds).value

        let runtime = payload.applicationTimeMetrics
        input.backgroundAudioSeconds = runtime?.cumulativeBackgroundAudioTime.converted(to: .seconds).value
        input.foregroundSeconds = runtime?.cumulativeForegroundTime.converted(to: .seconds).value
        input.backgroundSeconds = runtime?.cumulativeBackgroundTime.converted(to: .seconds).value

        let network = payload.networkTransferMetrics
        input.cellularUploadBytes = network?.cumulativeCellularUpload.converted(to: .bytes).value
        input.cellularDownloadBytes = network?.cumulativeCellularDownload.converted(to: .bytes).value
        input.wifiUploadBytes = network?.cumulativeWifiUpload.converted(to: .bytes).value
        input.wifiDownloadBytes = network?.cumulativeWifiDownload.converted(to: .bytes).value
        return PowerDailyMetrics(input)
    }
}
#endif
