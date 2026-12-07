import Darwin
import Foundation
import Testing
@testable import HailCore

@MainActor
struct PowerArchiveExecutorTests {
    @Test func clearOrdersBothArchivesAroundItWithoutRunningArchiveWorkOnMain() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let store = fixture.store
        let clock = PowerSamplerTests.FakeClock()
        let battery = PowerSamplerTests.FakeBattery()
        let sampler = PowerSampler(battery: battery, store: store, now: { clock.date }, instant: { clock.instant })
        let gate = AsyncStream<Void>.makeStream()
        let blocked = store.enqueue { archive in
            for await _ in gate.stream {}
            let onMain = pthread_main_np() != 0
            try archive.append(PowerStoreFixture.sample(), now: PowerStoreFixture.date, startsNewTimeline: false)
            return onMain
        }
        let launch = sampler.sample(.launch, mode: .ambientOn)
        let before = store.appendDailyMetrics([daily(at: clock.date)], now: clock.date)
        let clear = store.clear()
        clock.advance(1)
        battery.level = 0.5
        let after = sampler.sample(.modeChange, mode: .media)
        let metrics = daily(at: clock.date)
        let afterDaily = store.appendDailyMetrics([metrics], now: clock.date)
        #expect(battery.reads == 2)
        gate.continuation.finish()

        try await afterDaily.value
        try await after?.value
        try await clear.value
        try await before.value
        try await launch?.value
        let archiveRanOnMain = try await blocked.value
        #expect(!archiveRanOnMain)
        let samples = try await store.load(now: clock.date).value
        #expect(samples.map(\.mode) == [.media])
        #expect(samples.map(\.batteryLevel) == [0.5])
        #expect(try await store.loadDailyMetrics(now: clock.date).value == [metrics])
    }

    @Test(arguments: [PowerSample.Trigger.background, .modeChange])
    func failedAppendDoesNotDeduplicateAnAlreadyQueuedRetry(trigger: PowerSample.Trigger) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let blocked = fixture.directory.appendingPathComponent("blocked")
        let saved = fixture.directory.appendingPathComponent("saved")
        let store = PowerTelemetryStore(directory: blocked)
        let clock = PowerSamplerTests.FakeClock()
        let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: store,
                                   now: { clock.date }, instant: { clock.instant })
        let launchedAt = clock.date
        try await sampler.sample(.launch, mode: .ambientOff)?.value
        clock.advance(1)
        try FileManager.default.moveItem(at: blocked, to: saved)
        try Data().write(to: blocked)

        let failed = try #require(sampler.sample(trigger, mode: .media))
        let unblock = store.enqueue { _ in
            try FileManager.default.removeItem(at: blocked)
            try FileManager.default.moveItem(at: saved, to: blocked)
        }
        clock.advance(1)
        let retry = sampler.sample(trigger, mode: .media)
        let duplicate = sampler.sample(trigger, mode: .media)

        await #expect(throws: (any Error).self) { try await failed.value }
        try await unblock.value
        try await retry?.value
        try await duplicate?.value
        let samples = try await store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, trigger])
        #expect(samples.map(\.timestamp) == [launchedAt, clock.date])
    }

    private func daily(at date: Date) -> PowerDailyMetrics {
        PowerDailyMetrics(period: (date.addingTimeInterval(-PowerStoreFixture.day), date))
    }
}
