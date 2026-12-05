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

    @Test func roundTripsReplacesRepeatedRangeAndExcludesEveryInodeFromBackup() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = dailyFile(in: fixture)
        let first = summary()
        try fixture.store.appendDailyMetrics(first, now: Fixture.date)
        try expectBackupExclusion(file)
        let bytes = try Data(contentsOf: file)
        let heldOpen = try FileHandle(forReadingFrom: file)
        defer { try? heldOpen.close() }

        let replacement = summary(cpuSeconds: 42)
        try fixture.store.appendDailyMetrics(replacement, now: Fixture.date)
        try expectBackupExclusion(file)
        #expect(try heldOpen.readToEnd() == bytes)
        let reopened = PowerTelemetryStore(directory: fixture.directory)
        #expect(try reopened.loadDailyMetrics(now: Fixture.date) == [replacement])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == [file.lastPathComponent])
    }

    @Test func prunesOnAppendAndLoadByTheCloseOfTheCollectionRange() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cutoff = Fixture.date.addingTimeInterval(-14 * Fixture.day)
        let expiredAt = cutoff.addingTimeInterval(-1)
        try fixture.store.appendDailyMetrics(summary(ending: expiredAt), now: expiredAt)
        try fixture.store.appendDailyMetrics(summary(ending: cutoff), now: Fixture.date)
        try fixture.store.appendDailyMetrics(summary(), now: Fixture.date)
        try fixture.store.appendDailyMetrics(summary(ending: Fixture.date.addingTimeInterval(1)), now: Fixture.date)
        try fixture.store.appendDailyMetrics(PowerDailyMetrics(.init()), now: Fixture.date)

        let file = dailyFile(in: fixture)
        #expect(try storedCount(file) == 2)
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date) == [summary(ending: cutoff), summary()])
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date.addingTimeInterval(1)) == [summary()])
        #expect(try storedCount(file) == 1)
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date.addingTimeInterval(15 * Fixture.day)).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func keepsTheNewestBoundedCountEvenWhenDeliveredOutOfOrder() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let summaries = (0..<35).map { offset in summary(ending: Fixture.date.addingTimeInterval(-Double(offset))) }
        for summary in summaries {
            try fixture.store.appendDailyMetrics(summary, now: Fixture.date)
        }
        #expect(try storedCount(dailyFile(in: fixture)) == 32)
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date) == Array(summaries.prefix(32).reversed()))
    }

    @Test(arguments: [Data("{invalid".utf8), Data("{\"version\":999,\"metrics\":[]}".utf8),
                      Data(repeating: 32, count: 1_048_577)])
    func recoversFromCorruptFutureAndOversizedArchives(contents: Data) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = dailyFile(in: fixture)
        try fixture.store.append(Fixture.sample(), now: Fixture.date)
        try contents.write(to: file)
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try contents.write(to: file)
        try fixture.store.appendDailyMetrics(summary(), now: Fixture.date)
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date) == [summary()])
        #expect(try fixture.store.load(now: Fixture.date) == [Fixture.sample()])
    }

    @Test func clearDeletesBothArchivesAndTheirStagingFilesImmediately() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.store.append(Fixture.sample(), now: Fixture.date)
        try fixture.store.appendDailyMetrics(summary(), now: Fixture.date)
        for name in [".power-telemetry.pending", ".power-daily-metrics.pending"] {
            try Data().write(to: fixture.directory.appendingPathComponent(name))
        }

        try fixture.store.clear()
        try fixture.store.clear()
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
        #expect(try fixture.store.load(now: Fixture.date).isEmpty)
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date).isEmpty)

        try fixture.store.append(Fixture.sample(), now: Fixture.date)
        try fixture.store.appendDailyMetrics(summary(), now: Fixture.date)
        #expect(try fixture.store.load(now: Fixture.date) == [Fixture.sample()])
        #expect(try fixture.store.loadDailyMetrics(now: Fixture.date) == [summary()])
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
