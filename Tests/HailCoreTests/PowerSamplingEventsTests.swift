import Foundation
import Testing
@testable import HailCore

@MainActor
struct PowerSamplingEventsTests {
    @Test func recordsLaunchInPrivacyAndOnlyRealProcessModeChanges() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = PowerSamplerTests.FakeClock()
        let battery = PowerSamplerTests.FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })
        let events = PowerSamplingEvents(sampler: sampler)
        let changes: [[PowerMode]] = [
            [.ambientOn, .privacy], [.privacy, .media], [.media, .ambientOn],
            [.media], [.ambientOn], [.ambientOff], [.ambientOff, .privacy]
        ]
        for stationModes in changes {
            try await events.observeMode(PowerSamplingEvents.processMode(stationModes: stationModes)).sample?.value
            clock.advance(300)
        }
        try await events.observeMode(PowerSamplingEvents.processMode(stationModes: [.ambientOff])).sample?.value
        try await events.observeMode(PowerSamplingEvents.processMode(stationModes: [])).sample?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.mode) == [.privacy, .media, .ambientOn, .ambientOff, .privacy, .ambientOff, .privacy])
        #expect(samples.map(\.trigger) == [nil, .modeChange, .modeChange, .modeChange, nil, .modeChange, nil])
        #expect(samples.map(\.appLaunched) == [true, false, false, false, false, false, false])
        let launch = try #require(samples.first)
        #expect(launch.batteryLevel == battery.level)
        #expect(launch.charging == .unplugged)
        #expect(launch.lowPowerMode == nil)
        #expect(launch.thermal == nil)
        #expect(battery.reads == 7)
    }

    @Test func unchangedModeRetriesFailedLaunchAndRecordsItOnce() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let blocked = fixture.directory.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let store = PowerTelemetryStore(directory: blocked)
        let clock = PowerSamplerTests.FakeClock()
        let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: store,
                                   now: { clock.date }, instant: { clock.instant })
        let events = PowerSamplingEvents(sampler: sampler)

        let launch = try #require(events.observeMode(.privacy).sample)
        #expect(events.observeMode(.privacy).sample == nil)
        await #expect(throws: (any Error).self) { try await launch.value }
        try FileManager.default.removeItem(at: blocked)
        #expect(try await store.load(now: clock.date).value.isEmpty)
        let retry = try #require(events.observeMode(.privacy).sample)
        let following = try #require(events.observeMode(.media).sample)
        try await following.value
        try await retry.value
        #expect(events.observeMode(.media).sample == nil)

        let samples = try await store.load(now: clock.date).value
        #expect(samples.map(\.appLaunched) == [true, false])
        #expect(samples.map(\.mode) == [.privacy, .media])
    }

    @Test func periodicTicksKeepTheirCadenceAndRecordTheFirstSuccessfulWriteAsLaunch() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let blocked = fixture.directory.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let store = PowerTelemetryStore(directory: blocked)
        let clock = PowerSamplerTests.FakeClock()
        let battery = PowerSamplerTests.FakeBattery()
        var waits = 0
        let sampler = PowerSampler(
            battery: battery, store: store, now: { clock.date }, instant: { clock.instant },
            sleepUntil: { deadline in
                #expect(deadline == clock.instant.advanced(by: .seconds(900)))
                waits += 1
                if waits == 2 { try FileManager.default.removeItem(at: blocked) }
                if waits == 5 { throw CancellationError() }
                clock.advance(900)
            }
        )

        let launch = try #require(PowerSamplingEvents(sampler: sampler).observeMode(.media).sample)
        await #expect(throws: (any Error).self) { try await launch.value }
        await #expect(throws: CancellationError.self) {
            try await sampler.runPeriodicSampling(continueAfterWriteFailure: true) { .media }
        }
        let samples = try await store.load(now: clock.date).value
        #expect(samples.map(\.mode) == [.media, .media, .media])
        #expect(samples.map(\.trigger) == [.launch, .periodic, .periodic])
        #expect(samples.map(\.appLaunched) == [true, false, false])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [1_800, 2_700, 3_600])
        #expect(battery.reads == 5)
    }

    @Test func periodicTickPrunesAnExpiredDailySummaryWithoutDelivery() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = PowerSamplerTests.FakeClock()
        let dailyFile = fixture.directory.appendingPathComponent("power-daily-metrics.json")
        let end = clock.date.addingTimeInterval(-14 * PowerStoreFixture.day)
        let metrics = PowerDailyMetrics(period: (end.addingTimeInterval(-PowerStoreFixture.day), end))
        try await fixture.store.appendDailyMetrics([metrics], now: clock.date).value
        #expect(FileManager.default.fileExists(atPath: dailyFile.path))
        var ticked = false
        let sampler = PowerSampler(
            battery: PowerSamplerTests.FakeBattery(), store: fixture.store,
            now: { clock.date }, instant: { clock.instant },
            sleepUntil: { _ in
                if ticked { throw CancellationError() }
                ticked = true
                clock.advance(900)
            }
        )
        await #expect(throws: CancellationError.self) {
            try await sampler.runPeriodicSampling { .ambientOff }
        }
        #expect(!FileManager.default.fileExists(atPath: dailyFile.path))
        #expect(try await fixture.store.load(now: clock.date).value.map(\.trigger) == [.launch])
    }
}
