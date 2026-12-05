import Foundation
import Testing
@testable import HailCore

struct PowerStoreFixture {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let day: TimeInterval = 86_400

    let directory: URL
    let file: URL
    let store: PowerTelemetryStore

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        file = directory.appendingPathComponent("power-telemetry.json")
        store = PowerTelemetryStore(directory: directory)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    static func sample(at date: Date = date, level: Double? = 0.75, mode: PowerMode = .ambientOn,
                       charging: PowerSample.ChargingState = .unplugged,
                       trigger: PowerSample.Trigger = .periodic) -> PowerSample {
        PowerSample(timestamp: date, mode: mode,
                    battery: PowerBatteryStatus(level: level, charging: charging, lowPowerMode: false, thermal: .fair),
                    trigger: trigger)
    }
}

struct PowerTelemetryStoreTests {
    private typealias Fixture = PowerStoreFixture

    @Test func roundTripUsesAtomicReplacementAndExcludesBothVersionsFromBackup() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = Fixture.sample()
        let second = Fixture.sample(at: Fixture.date.addingTimeInterval(900), level: nil)
        try fixture.store.append(first, now: Fixture.date)
        try expectBackupExclusion(fixture.file)

        let original = try Data(contentsOf: fixture.file)
        let heldOpen = try FileHandle(forReadingFrom: fixture.file)
        defer { try? heldOpen.close() }
        try fixture.store.append(second, now: second.timestamp)

        #expect(try heldOpen.readToEnd() == original)
        try expectBackupExclusion(fixture.file)
        let reopened = PowerTelemetryStore(directory: fixture.directory)
        #expect(try reopened.load(now: second.timestamp) == [first, second])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == [
            fixture.file.lastPathComponent
        ])
    }

    @Test func prunesOnAppendAndLoadAndDeletesWhenAllSamplesExpire() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cutoff = Fixture.date.addingTimeInterval(-14 * Fixture.day)
        let expired = Fixture.sample(at: cutoff.addingTimeInterval(-1))
        let edge = Fixture.sample(at: cutoff)
        try fixture.store.append(expired, now: expired.timestamp)
        try fixture.store.append(edge, now: edge.timestamp)
        try fixture.store.append(Fixture.sample(), now: Fixture.date)
        #expect(try storedCount(fixture.file) == 2)
        #expect(try fixture.store.load(now: Fixture.date) == [edge, Fixture.sample()])

        #expect(try fixture.store.load(now: Fixture.date.addingTimeInterval(1)) == [Fixture.sample()])
        #expect(try storedCount(fixture.file) == 1)
        #expect(try fixture.store.load(now: Fixture.date.addingTimeInterval(15 * Fixture.day)).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
    }

    @Test func clearDeletesImmediatelyAndAllowsNewSamples() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.store.append(Fixture.sample(), now: Fixture.date)
        try fixture.store.clear()
        try fixture.store.clear()
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
        #expect(try fixture.store.load(now: Fixture.date).isEmpty)
        try fixture.store.append(Fixture.sample(), now: Fixture.date)
        #expect(try fixture.store.load(now: Fixture.date) == [Fixture.sample()])
    }

    @Test(arguments: ["{invalid", "{\"version\":999,\"samples\":[]}"])
    func recoversFromCorruptOrFutureArchives(contents: String) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Data(contents.utf8).write(to: fixture.file)
        #expect(try fixture.store.load(now: Fixture.date).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
        try Data(contents.utf8).write(to: fixture.file)
        try fixture.store.append(Fixture.sample(), now: Fixture.date)
        #expect(try fixture.store.load(now: Fixture.date) == [Fixture.sample()])
    }

    @Test func limitsSampleCountAndRejectsOversizedArchives() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let old = Fixture.sample(at: Fixture.date.addingTimeInterval(-1))
        let sample = Fixture.sample()
        let encoded = try JSONEncoder().encode(old)
        let row = try #require(String(data: encoded, encoding: .utf8))
        let rows = Array(repeating: row, count: 4_096).joined(separator: ",")
        try Data("{\"version\":1,\"samples\":[\(rows)]}".utf8).write(to: fixture.file)

        try fixture.store.append(sample, now: Fixture.date)
        let loaded = try fixture.store.load(now: Fixture.date)
        #expect(loaded.count == 4_096)
        #expect(loaded.last == sample)

        var oversized = Data("{\"version\":1,\"samples\":[\(row)]}".utf8)
        oversized.append(Data(repeating: 32, count: 1_048_577 - oversized.count))
        try oversized.write(to: fixture.file)
        #expect(try fixture.store.load(now: Fixture.date).isEmpty)
    }

    @Test func pruningFutureSamplesOnReloadDoesNotJoinBothSidesOfTheRollback() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let earlier = Fixture.sample(at: Fixture.date.addingTimeInterval(-3_600), level: 0.90)
        let future = Fixture.sample(at: Fixture.date.addingTimeInterval(3_600), level: 0.81)
        try fixture.store.append(earlier, now: earlier.timestamp)
        try fixture.store.append(future, now: future.timestamp)

        let reopened = PowerTelemetryStore(directory: fixture.directory)
        #expect(try reopened.load(now: Fixture.date).count == 1)
        try reopened.append(Fixture.sample(level: 0.84), now: Fixture.date)
        let rollup = PowerRollup(samples: try reopened.load(now: Fixture.date), now: Fixture.date)
        #expect(rollup.estimates.allSatisfy { $0.unpluggedHours == 0 && $0.percentPerHour == nil })
    }

    @Test func legacyArchiveKeepsKnownLaunchBoundariesAndDoesNotBridgeUnknownOnes() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let legacy = [
            Fixture.sample(at: Fixture.date.addingTimeInterval(-10_800), level: 0.95),
            Fixture.sample(at: Fixture.date.addingTimeInterval(-5_400), level: 0.89, trigger: .launch),
            Fixture.sample(at: Fixture.date.addingTimeInterval(-2_700), level: 0.85, mode: .privacy)
        ]
        let data = try JSONEncoder().encode(legacy)
        var rows = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        for index in rows.indices { rows[index].removeValue(forKey: "appLaunched") }
        try JSONSerialization.data(withJSONObject: ["version": 1, "samples": rows]).write(to: fixture.file)

        let decoded = try fixture.store.load(now: Fixture.date)
        #expect(decoded.map(\.timestamp) == legacy.map(\.timestamp))
        #expect(decoded.map(\.batteryLevel) == [0.95, 0.89, nil])
        #expect(decoded.map(\.appLaunched) == [false, true, false])

        try fixture.store.append(Fixture.sample(level: 0.80), now: Fixture.date)
        let rollup = PowerRollup(samples: try fixture.store.load(now: Fixture.date), now: Fixture.date)
        #expect(rollup.estimates.allSatisfy { $0.unpluggedHours == 0 && $0.percentPerHour == nil })
    }

    private func storedCount(_ file: URL) throws -> Int {
        let archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let samples = try #require(archive["samples"] as? [[String: Any]])
        return samples.count
    }

    private func expectBackupExclusion(_ file: URL) throws {
        let freshURL = URL(fileURLWithPath: file.path)
        #expect(try freshURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
}
