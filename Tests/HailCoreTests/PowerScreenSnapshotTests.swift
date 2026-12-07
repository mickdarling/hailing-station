import Foundation
import Testing
@testable import HailCore

struct PowerScreenSnapshotTests {
    private typealias Fixture = PowerStoreFixture
    private let locale = Locale(identifier: "en_US_POSIX")

    @Test func ratesUseTheUnpluggedHourThresholdAndCopyUsesTheExistingFormat() throws {
        let samples = [
            Fixture.sample(at: Fixture.date.addingTimeInterval(-8 * Fixture.day), level: 0.99, mode: .media),
            Fixture.sample(at: Fixture.date.addingTimeInterval(-12_600), level: 0.90),
            Fixture.sample(at: Fixture.date.addingTimeInterval(-9_000), level: 0.84, mode: .ambientOff),
            Fixture.sample(at: Fixture.date.addingTimeInterval(-5_400), level: 0.83, mode: .media),
            Fixture.sample(at: Fixture.date.addingTimeInterval(-3_601), level: 0.81, mode: .privacy),
            Fixture.sample(at: Fixture.date.addingTimeInterval(-1), level: 0.79, mode: .privacy),
            Fixture.sample(level: 0.79, mode: .privacy, charging: .charging)
        ]
        let screen = snapshot(samples: samples)
        let estimates = Dictionary(uniqueKeysWithValues: screen.rollup.estimates.map { ($0.mode, $0) })
        let ambient = try #require(estimates[.ambientOn])
        let media = try #require(estimates[.media])
        let privacy = try #require(estimates[.privacy])
        #expect(ambient.unpluggedHours == 1)
        #expect(screen.rate(for: ambient)?.text == "6.0%/h")
        #expect(screen.rate(for: ambient)?.spoken == "6.0 percent per hour")
        #expect(media.unpluggedHours == 1_799.0 / 3_600)
        #expect(screen.rate(for: media) == nil)
        #expect(screen.rate(for: privacy)?.text == "2.0%/h")
        #expect(PowerSummaryText.render(screen.rollup) == """
            Power summary (UTC): 2027-01-08 to 2027-01-15
            Ambient on: 6.0%/hour (1.0 hours unplugged)
            Ambient off: 1.0%/hour (1.0 hours unplugged)
            Privacy: 2.0%/hour (1.0 hours unplugged)
            Media: not enough data (0.5 hours unplugged)
            """)
    }

    @Test func selectsYesterdaysLatestCollectionAndConvertsAllFourNetworkFields() throws {
        let today = Calendar.utc.startOfDay(for: Fixture.date)
        let yesterday = today.addingTimeInterval(-Fixture.day)
        let selected = PowerDailyMetrics(
            period: (yesterday, today), cpuSeconds: 150, backgroundAudioSeconds: 5_400,
            networkBytes: (cellular: (250_000, 750_000), wifi: (1_500_000, 2_000_000))
        )
        let earlier = PowerDailyMetrics(period: (yesterday, today.addingTimeInterval(-1)), cpuSeconds: 600)
        let older = PowerDailyMetrics(period: (yesterday.addingTimeInterval(-Fixture.day), yesterday))
        let current = PowerDailyMetrics(period: (today, Fixture.date), cpuSeconds: 900)
        let daily = try #require(snapshot(metrics: [selected, current, earlier, older]).yesterday)
        #expect(daily.backgroundAudio?.text == "1.5 h")
        #expect(daily.backgroundAudio?.spoken == "1.5 hours")
        #expect(daily.cpu?.text == "2.5 min")
        #expect(daily.network?.text == "4.5 MB")
        #expect(daily.network?.spoken == "4.5 megabytes")
        #expect(snapshot(metrics: [older, current]).yesterday == nil)
    }

    @Test func missingMeasurementsStayMissingAndZeroIsAReading() throws {
        let today = Calendar.utc.startOfDay(for: Fixture.date)
        let metrics = PowerDailyMetrics(period: (today.addingTimeInterval(-Fixture.day), today), cpuSeconds: 0)
        let daily = try #require(snapshot(metrics: [metrics]).yesterday)
        #expect(daily.backgroundAudio == nil)
        #expect(daily.cpu?.spoken == "0.0 minutes")
        #expect(daily.network == nil)
    }

    @Test func clearAndReloadUseTheSameStoreAndProduceEmptyScreenAndCopyText() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let previous = Fixture.sample(at: Fixture.date.addingTimeInterval(-3_600), level: 0.80)
        try await fixture.store.append(previous, now: Fixture.date).value
        try await fixture.store.append(Fixture.sample(), now: Fixture.date).value
        let today = Calendar.utc.startOfDay(for: Fixture.date)
        let daily = PowerDailyMetrics(period: (today.addingTimeInterval(-Fixture.day), today), cpuSeconds: 120)
        try await fixture.store.appendDailyMetrics([daily], now: Fixture.date).value
        let before = try await fixture.store.loadScreen(now: Fixture.date, calendar: .utc, locale: locale).value
        #expect(before.rollup.estimates.contains { before.rate(for: $0) != nil })
        #expect(before.yesterday?.cpu?.text == "2.0 min")
        for name in [".power-telemetry.pending", ".power-daily-metrics.pending"] {
            try Data().write(to: fixture.directory.appendingPathComponent(name))
        }
        try await fixture.store.clear().value
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
        let empty = try await fixture.store.loadScreen(now: Fixture.date, calendar: .utc, locale: locale).value
        #expect(empty.rollup.estimates.count == 4)
        #expect(empty.rollup.estimates.allSatisfy { empty.rate(for: $0) == nil })
        #expect(empty.yesterday == nil)
        #expect(PowerSummaryText.render(empty.rollup) == """
            Power summary (UTC): 2027-01-08 to 2027-01-15
            Ambient on: not enough data (0.0 hours unplugged)
            Ambient off: not enough data (0.0 hours unplugged)
            Privacy: not enough data (0.0 hours unplugged)
            Media: not enough data (0.0 hours unplugged)
            """)
    }

    private func snapshot(samples: [PowerSample] = [], metrics: [PowerDailyMetrics] = []) -> PowerScreenSnapshot {
        PowerScreenSnapshot(samples: samples, metrics: metrics, now: Fixture.date, calendar: .utc, locale: locale)
    }
}

private extension Calendar {
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        return calendar
    }
}
