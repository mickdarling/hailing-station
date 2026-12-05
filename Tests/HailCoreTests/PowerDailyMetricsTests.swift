import Foundation
import Testing
@testable import HailCore

struct PowerDailyMetricsTests {
    private typealias Fixture = PowerStoreFixture

    @Test func mapsExactlyTheAllowedNumbers() throws {
        var input = PowerDailyMetrics.Input()
        input.periodStart = Fixture.date.addingTimeInterval(-Fixture.day)
        input.periodEnd = Fixture.date
        input.cpuSeconds = 1.25
        input.backgroundAudioSeconds = 2.5
        input.foregroundSeconds = 3.75
        input.backgroundSeconds = 4.125
        input.cellularUploadBytes = 51
        input.cellularDownloadBytes = 62
        input.wifiUploadBytes = 73
        input.wifiDownloadBytes = 84

        let summary = PowerDailyMetrics(input)
        let encoded = try JSONEncoder().encode(summary)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Double])
        #expect(fields == [
            "periodStart": Fixture.date.timeIntervalSinceReferenceDate - Fixture.day,
            "periodEnd": Fixture.date.timeIntervalSinceReferenceDate,
            "cpuSeconds": 1.25, "backgroundAudioSeconds": 2.5, "foregroundSeconds": 3.75, "backgroundSeconds": 4.125,
            "cellularUploadBytes": 51, "cellularDownloadBytes": 62, "wifiUploadBytes": 73, "wifiDownloadBytes": 84
        ])
        #expect(try JSONDecoder().decode(PowerDailyMetrics.self, from: encoded) == summary)
        let empty = PowerDailyMetrics(.init())
        #expect(try JSONEncoder().encode(empty) == Data("{}".utf8))
        #expect(try JSONDecoder().decode(PowerDailyMetrics.self, from: Data("{}".utf8)) == empty)
    }

    @Test func roundTripsReplacesRepeatedRangeAndExcludesEveryInodeFromBackup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = dailyFile(in: fixture)
        let first = summary()
        try await fixture.store.appendDailyMetrics([first], now: Fixture.date).value
        try expectBackupExclusion(file)
        let bytes = try Data(contentsOf: file)
        let heldOpen = try FileHandle(forReadingFrom: file)
        defer { try? heldOpen.close() }

        let replacement = summary(cpuSeconds: 42)
        try await fixture.store.appendDailyMetrics([replacement], now: Fixture.date).value
        try expectBackupExclusion(file)
        #expect(try heldOpen.readToEnd() == bytes)
        let reopened = PowerTelemetryStore(directory: fixture.directory)
        #expect(try await reopened.loadDailyMetrics(now: Fixture.date).value == [replacement])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == [file.lastPathComponent])
    }

    @Test func prunesOnAppendAndLoadByTheCloseOfTheCollectionRange() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cutoff = Fixture.date.addingTimeInterval(-14 * Fixture.day)
        let expiredAt = cutoff.addingTimeInterval(-1)
        try await fixture.store.appendDailyMetrics([summary(ending: expiredAt)], now: expiredAt).value
        try await fixture.store.appendDailyMetrics([summary(ending: cutoff)], now: Fixture.date).value
        try await fixture.store.appendDailyMetrics([summary()], now: Fixture.date).value
        let future = summary(ending: Fixture.date.addingTimeInterval(1))
        try await fixture.store.appendDailyMetrics([future], now: Fixture.date).value
        try await fixture.store.appendDailyMetrics([PowerDailyMetrics(.init())], now: Fixture.date).value

        let file = dailyFile(in: fixture)
        #expect(try storedCount(file) == 2)
        let atCutoff = try await fixture.store.loadDailyMetrics(now: Fixture.date).value
        #expect(atCutoff == [summary(ending: cutoff), summary()])
        #expect(try await fixture.store.loadDailyMetrics(now: Fixture.date.addingTimeInterval(1)).value == [summary()])
        #expect(try storedCount(file) == 1)
        let afterRetention = Fixture.date.addingTimeInterval(15 * Fixture.day)
        let expired = try await fixture.store.loadDailyMetrics(now: afterRetention).value
        #expect(expired.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func keepsTheNewestBoundedCountEvenWhenDeliveredOutOfOrder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let summaries = (0..<35).map { offset in summary(ending: Fixture.date.addingTimeInterval(-Double(offset))) }
        for summary in summaries {
            try await fixture.store.appendDailyMetrics([summary], now: Fixture.date).value
        }
        #expect(try storedCount(dailyFile(in: fixture)) == 32)
        let loaded = try await fixture.store.loadDailyMetrics(now: Fixture.date).value
        #expect(loaded == Array(summaries.prefix(32).reversed()))
    }

    @Test(arguments: [Data("{invalid".utf8), Data("{\"version\":999,\"metrics\":[]}".utf8),
                      Data(repeating: 32, count: 1_048_577)])
    func recoversFromCorruptFutureAndOversizedArchives(contents: Data) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = dailyFile(in: fixture)
        try await fixture.store.append(Fixture.sample(), now: Fixture.date).value
        try contents.write(to: file)
        #expect(try await fixture.store.loadDailyMetrics(now: Fixture.date).value.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try contents.write(to: file)
        try await fixture.store.appendDailyMetrics([summary()], now: Fixture.date).value
        #expect(try await fixture.store.loadDailyMetrics(now: Fixture.date).value == [summary()])
        #expect(try await fixture.store.load(now: Fixture.date).value == [Fixture.sample()])
    }

    @Test func clearDeletesBothArchivesAndTheirStagingFilesImmediately() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.store.append(Fixture.sample(), now: Fixture.date).value
        try await fixture.store.appendDailyMetrics([summary()], now: Fixture.date).value
        for name in [".power-telemetry.pending", ".power-daily-metrics.pending"] {
            try Data().write(to: fixture.directory.appendingPathComponent(name))
        }

        try await fixture.store.clear().value
        try await fixture.store.clear().value
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
        #expect(try await fixture.store.load(now: Fixture.date).value.isEmpty)
        #expect(try await fixture.store.loadDailyMetrics(now: Fixture.date).value.isEmpty)

        try await fixture.store.append(Fixture.sample(), now: Fixture.date).value
        try await fixture.store.appendDailyMetrics([summary()], now: Fixture.date).value
        #expect(try await fixture.store.load(now: Fixture.date).value == [Fixture.sample()])
        #expect(try await fixture.store.loadDailyMetrics(now: Fixture.date).value == [summary()])
    }

    private func summary(ending: Date = Fixture.date, cpuSeconds: Double? = nil) -> PowerDailyMetrics {
        var input = PowerDailyMetrics.Input()
        input.periodStart = ending.addingTimeInterval(-Fixture.day)
        input.periodEnd = ending
        input.cpuSeconds = cpuSeconds
        return PowerDailyMetrics(input)
    }

    private func dailyFile(in fixture: Fixture) -> URL {
        fixture.directory.appendingPathComponent("power-daily-metrics.json")
    }

    private func expectBackupExclusion(_ file: URL) throws {
        let freshURL = URL(fileURLWithPath: file.path)
        #expect(try freshURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    private func storedCount(_ file: URL) throws -> Int {
        let archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return try #require(archive["metrics"] as? [[String: Any]]).count
    }
}
