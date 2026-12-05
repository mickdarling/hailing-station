import Foundation
import Testing
@testable import HailCore

@MainActor
struct PowerSamplingEventsTests {
    @Test func recordsLaunchInPrivacyAndOnlyRealProcessModeChanges() throws {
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
            events.observeMode(PowerSamplingEvents.processMode(stationModes: stationModes))
            clock.advance(300)
        }
        events.observeMode(PowerSamplingEvents.processMode(stationModes: []))

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.mode) == [.privacy, .media, .ambientOn, .ambientOff, .privacy, .ambientOff])
        #expect(samples.map(\.trigger) == [nil, .modeChange, .modeChange, .modeChange, nil, .modeChange])
        #expect(samples.map(\.appLaunched) == [true, false, false, false, false, false])
        let launch = try #require(samples.first)
        #expect(launch.batteryLevel == battery.level)
        #expect(launch.charging == .unplugged)
        #expect(launch.lowPowerMode == nil)
        #expect(launch.thermal == nil)
        #expect(battery.reads == 6)
    }

    @Test func continuingAfterWriteFailureWaitsForTheNextPeriodicDeadline() async throws {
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
                if waits == 3 { throw CancellationError() }
                clock.advance(900)
            }
        )

        await #expect(throws: CancellationError.self) {
            try await sampler.runPeriodicSampling(continueAfterWriteFailure: true) { .media }
        }
        let samples = try store.load(now: clock.date)
        #expect(samples.map(\.mode) == [.media])
        #expect(samples.map(\.timestamp) == [PowerStoreFixture.date.addingTimeInterval(1_800)])
        #expect(battery.reads == 2)
    }
}
