public import Foundation
import Synchronization

/// One store per caller-supplied directory. Operations on that instance are serialized, including Clear and pruning.
public final class PowerTelemetryStore: Sendable {
    private static let retention: TimeInterval = 14 * 24 * 60 * 60
    private static let maximumSamples = 4_096
    private static let maximumDailySummaries = 32

    private struct SampleArchive: PowerArchive {
        let version: Int
        let samples: [PowerSample]
    }

    private struct DailyArchive: PowerArchive {
        let version: Int
        let metrics: [PowerDailyMetrics]
    }

    private let sampleFile: PowerArchiveFile
    private let dailyFile: PowerArchiveFile
    private let lock = Mutex(())

    public init(directory: URL) {
        sampleFile = PowerArchiveFile(directory: directory, name: "power-telemetry")
        dailyFile = PowerArchiveFile(directory: directory, name: "power-daily-metrics")
    }

    public func append(_ sample: PowerSample, now: Date = .now) throws {
        try append(sample, now: now, startsNewTimeline: false)
    }

    func append(_ sample: PowerSample, now: Date, startsNewTimeline: Bool) throws {
        try lock.withLock { _ in
            let previous = try sampleFile.read(SampleArchive.self)?.samples ?? []
            let discontinuity = previous.last.map { startsNewTimeline || sample.timestamp < $0.timestamp } ?? false
            let next = discontinuity && !sample.appLaunched ? sample.discardingBatteryLevel() : sample
            try writeSamples(retained(previous + [next], now: now))
        }
    }

    public func load(now: Date = .now) throws -> [PowerSample] {
        try lock.withLock { _ in
            try PowerArchiveFile.removeIfPresent(sampleFile.pending)
            let samples = try sampleFile.read(SampleArchive.self)?.samples ?? []
            let kept = retained(samples, now: now)
            if kept != samples { try writeSamples(kept) }
            return kept
        }
    }

    /// MetricKit can deliver a range again. Replace the previous summary for that range.
    public func appendDailyMetrics(_ summary: PowerDailyMetrics, now: Date = .now) throws {
        try lock.withLock { _ in
            let previous = try dailyFile.read(DailyArchive.self)?.metrics ?? []
            let kept = retainedDailyMetrics(previous + [summary], now: now)
            if kept != previous { try writeDailyMetrics(kept) }
        }
    }

    public func loadDailyMetrics(now: Date = .now) throws -> [PowerDailyMetrics] {
        try lock.withLock { _ in
            try PowerArchiveFile.removeIfPresent(dailyFile.pending)
            let previous = try dailyFile.read(DailyArchive.self)?.metrics ?? []
            let kept = retainedDailyMetrics(previous, now: now)
            if kept != previous { try writeDailyMetrics(kept) }
            return kept
        }
    }

    public func clear() throws {
        try lock.withLock { _ in
            let urls = [sampleFile.file, dailyFile.file, sampleFile.pending, dailyFile.pending]
            let removals = urls.map { url in Result { try PowerArchiveFile.removeIfPresent(url) } }
            for removal in removals { try removal.get() }
        }
    }

    private func retentionWindow(now: Date) -> ClosedRange<Date> {
        now.addingTimeInterval(-Self.retention)...now
    }

    private func retained(_ samples: [PowerSample], now: Date) -> [PowerSample] {
        let window = retentionWindow(now: now)
        var kept: [PowerSample] = []
        var skipped = false
        for sample in samples {
            guard window.contains(sample.timestamp) else {
                skipped = true
                continue
            }
            // Pruning an interior sample must not join the readings on either side of it.
            let startsAfterGap = skipped && !kept.isEmpty && !sample.appLaunched
            kept.append(startsAfterGap ? sample.discardingBatteryLevel() : sample)
            skipped = false
        }
        if skipped, let last = kept.popLast() {
            // If load prunes a tail after a clock rollback, a later append must not bridge that gap.
            kept.append(last.discardingBatteryLevel())
        }
        return Array(kept.suffix(Self.maximumSamples))
    }

    private func retainedDailyMetrics(_ summaries: [PowerDailyMetrics], now: Date) -> [PowerDailyMetrics] {
        let window = retentionWindow(now: now)
        var byPeriod: [ClosedRange<Date>: PowerDailyMetrics] = [:]
        for summary in summaries {
            // The close of the collection range dates the summary for retention.
            guard let period = summary.period, window.contains(period.upperBound) else { continue }
            byPeriod[period] = summary
        }
        let ordered = byPeriod.sorted {
            ($0.key.upperBound, $0.key.lowerBound) < ($1.key.upperBound, $1.key.lowerBound)
        }
        return ordered.suffix(Self.maximumDailySummaries).map(\.value)
    }

    private func writeSamples(_ samples: [PowerSample]) throws {
        try sampleFile.write(samples.isEmpty ? nil : SampleArchive(version: PowerArchiveFile.version, samples: samples))
    }

    private func writeDailyMetrics(_ metrics: [PowerDailyMetrics]) throws {
        try dailyFile.write(metrics.isEmpty ? nil : DailyArchive(version: PowerArchiveFile.version, metrics: metrics))
    }
}
