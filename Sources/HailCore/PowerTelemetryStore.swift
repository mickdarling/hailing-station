public import Foundation
import Synchronization

/// One store per directory. Each call reserves its place before returning an awaitable completion.
public final class PowerTelemetryStore: Sendable {
    private let archive: PowerTelemetryArchive
    private let tail = Mutex<(@Sendable () async -> Void)?>(nil)

    public init(directory: URL) {
        archive = PowerTelemetryArchive(directory: directory)
    }

    public func append(_ sample: PowerSample, now: Date = .now) -> Task<Void, any Error> {
        enqueue { try $0.append(sample, now: now, startsNewTimeline: false) }
    }

    public func load(now: Date = .now) -> Task<[PowerSample], any Error> {
        enqueue { try $0.load(now: now) }
    }

    /// MetricKit can deliver a range again. Replace the previous summary for that range.
    @discardableResult
    public func appendDailyMetrics(_ summaries: [PowerDailyMetrics], now: Date = .now) -> Task<Void, any Error> {
        enqueue { try $0.appendDailyMetrics(summaries, now: now) }
    }

    public func loadDailyMetrics(now: Date = .now) -> Task<[PowerDailyMetrics], any Error> {
        enqueue { try $0.loadDailyMetrics(now: now) }
    }

    @discardableResult
    public func pruneDailyMetrics(now: Date = .now) -> Task<Void, any Error> {
        enqueue { _ = try $0.loadDailyMetrics(now: now) }
    }

    public func clear() -> Task<Void, any Error> {
        enqueue { try $0.clear() }
    }

    func enqueue<Value: Sendable>(
        _ operation: @escaping @Sendable (isolated PowerTelemetryArchive) async throws -> Value
    ) -> Task<Value, any Error> {
        // The lock orders submissions only. No caller waits on the lock for archive work.
        tail.withLock { tail in
            let previous = tail
            let task = Task.detached(priority: .utility) { [archive] in
                await previous?()
                return try await operation(archive)
            }
            tail = { _ = await task.result }
            return task
        }
    }
}

/// Both files belong to the same executor. The store keeps the submission order even across actor hops.
actor PowerTelemetryArchive {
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
    init(directory: URL) {
        sampleFile = PowerArchiveFile(directory: directory, name: "power-telemetry")
        dailyFile = PowerArchiveFile(directory: directory, name: "power-daily-metrics")
    }

    func append(_ sample: PowerSample, now: Date, startsNewTimeline: Bool) throws {
        let previous = try sampleFile.read(SampleArchive.self)?.samples ?? []
        let discontinuity = previous.last.map { startsNewTimeline || sample.timestamp < $0.timestamp } ?? false
        let next = discontinuity && !sample.appLaunched ? sample.discardingBatteryLevel() : sample
        try writeSamples(retained(previous + [next], now: now))
    }

    func load(now: Date) throws -> [PowerSample] {
        try PowerArchiveFile.removeIfPresent(sampleFile.pending)
        let samples = try sampleFile.read(SampleArchive.self)?.samples ?? []
        let kept = retained(samples, now: now)
        if kept != samples { try writeSamples(kept) }
        return kept
    }

    func appendDailyMetrics(_ summaries: [PowerDailyMetrics], now: Date) throws {
        guard !summaries.isEmpty else { return }
        let previous = try dailyFile.read(DailyArchive.self)?.metrics ?? []
        let kept = retainedDailyMetrics(previous + summaries, now: now)
        if kept != previous { try writeDailyMetrics(kept) }
    }

    func loadDailyMetrics(now: Date) throws -> [PowerDailyMetrics] {
        try PowerArchiveFile.removeIfPresent(dailyFile.pending)
        let previous = try dailyFile.read(DailyArchive.self)?.metrics ?? []
        let kept = retainedDailyMetrics(previous, now: now)
        if kept != previous { try writeDailyMetrics(kept) }
        return kept
    }

    func clear() throws {
        let urls = [sampleFile.file, dailyFile.file, sampleFile.pending, dailyFile.pending]
        let removals = urls.map { url in Result { try PowerArchiveFile.removeIfPresent(url) } }
        for removal in removals { try removal.get() }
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
