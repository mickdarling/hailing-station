public import Foundation

/// Only the time range and cumulative measurements that the daily Power summary uses.
public struct PowerDailyMetrics: Codable, Equatable, Sendable {
    /// The platform supplies dates, seconds and bytes without passing a MetricKit payload into HailCore.
    public struct Input: Sendable {
        public var periodStart: Date?
        public var periodEnd: Date?
        public var cpuSeconds: Double?
        public var backgroundAudioSeconds: Double?
        public var foregroundSeconds: Double?
        public var backgroundSeconds: Double?
        public var cellularUploadBytes: Double?
        public var cellularDownloadBytes: Double?
        public var wifiUploadBytes: Double?
        public var wifiDownloadBytes: Double?

        public init() {}
    }

    public let periodStart: Date?
    public let periodEnd: Date?
    public let cpuSeconds: Double?
    public let backgroundAudioSeconds: Double?
    public let foregroundSeconds: Double?
    public let backgroundSeconds: Double?
    public let cellularUploadBytes: Double?
    public let cellularDownloadBytes: Double?
    public let wifiUploadBytes: Double?
    public let wifiDownloadBytes: Double?

    public init(_ input: Input) {
        periodStart = input.periodStart
        periodEnd = input.periodEnd
        cpuSeconds = input.cpuSeconds
        backgroundAudioSeconds = input.backgroundAudioSeconds
        foregroundSeconds = input.foregroundSeconds
        backgroundSeconds = input.backgroundSeconds
        cellularUploadBytes = input.cellularUploadBytes
        cellularDownloadBytes = input.cellularDownloadBytes
        wifiUploadBytes = input.wifiUploadBytes
        wifiDownloadBytes = input.wifiDownloadBytes
    }

    var period: ClosedRange<Date>? {
        guard let periodStart, let periodEnd, periodStart <= periodEnd else { return nil }
        return periodStart...periodEnd
    }
}
