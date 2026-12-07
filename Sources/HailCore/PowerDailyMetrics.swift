public import Foundation

/// Only the time range and cumulative measurements that the daily Power summary uses.
public struct PowerDailyMetrics: Codable, Equatable, Sendable {
    public typealias TransferBytes = (upload: Double?, download: Double?)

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

    /// Maps normalized dates, seconds and bytes to the fields kept in the archive.
    public init(
        period: (start: Date?, end: Date?) = (nil, nil), cpuSeconds: Double? = nil,
        appSeconds: (foreground: Double?, background: Double?) = (nil, nil), backgroundAudioSeconds: Double? = nil,
        networkBytes: (cellular: TransferBytes?, wifi: TransferBytes?) = (nil, nil)
    ) {
        periodStart = period.start
        periodEnd = period.end
        self.cpuSeconds = cpuSeconds
        self.backgroundAudioSeconds = backgroundAudioSeconds
        foregroundSeconds = appSeconds.foreground
        backgroundSeconds = appSeconds.background
        cellularUploadBytes = networkBytes.cellular?.upload
        cellularDownloadBytes = networkBytes.cellular?.download
        wifiUploadBytes = networkBytes.wifi?.upload
        wifiDownloadBytes = networkBytes.wifi?.download
    }

    var period: ClosedRange<Date>? {
        guard let periodStart, let periodEnd, periodStart <= periodEnd else { return nil }
        return periodStart...periodEnd
    }
}
