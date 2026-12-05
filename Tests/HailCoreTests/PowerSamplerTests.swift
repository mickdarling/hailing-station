import Foundation
import Testing
@testable import HailCore

@MainActor
struct PowerSamplerTests {
    final class FakeClock {
        var date = PowerStoreFixture.date
        var instant = ContinuousClock.now

        func advance(_ seconds: TimeInterval) {
            date.addTimeInterval(seconds)
            instant = instant.advanced(by: .seconds(seconds))
        }
    }

    final class FakeBattery: PowerBatteryReading {
        var reads = 0
        var level = 0.75

        func readBattery() -> PowerBatteryStatus {
            reads += 1
            return PowerBatteryStatus(level: level, charging: .unplugged, lowPowerMode: true, thermal: .serious)
        }
    }

    @Test func recordsEventsAndKeepsASeparatePeriodicCadence() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store, now: { clock.date },
                                   instant: { clock.instant })

        try await sampler.sample(.launch, mode: .ambientOff)?.value
        try await sampler.sample(.launch, mode: .ambientOff)?.value
        clock.advance(1)
        try await sampler.sample(.modeChange, mode: .ambientOn)?.value
        try await sampler.sample(.modeChange, mode: .ambientOn)?.value
        clock.advance(1)
        try await sampler.sample(.background, mode: .ambientOn)?.value
        try await sampler.sample(.background, mode: .ambientOn)?.value
        clock.advance(897)
        try await sampler.sample(.periodic, mode: .ambientOn)?.value
        #expect(battery.reads == 3)
        clock.advance(1)
        try await sampler.sample(.periodic, mode: .ambientOn)?.value
        try await sampler.sample(.periodic, mode: .ambientOn)?.value
        clock.advance(1)
        try await sampler.sample(.foreground, mode: .ambientOn)?.value
        clock.advance(899)
        try await sampler.sample(.periodic, mode: .ambientOn)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, .modeChange, .background, .periodic, .foreground, .periodic])
        #expect(samples.map(\.appLaunched) == [true, false, false, false, false, false])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 1, 2, 900, 901, 1800])
        #expect(battery.reads == 6)
    }

    @Test func periodicDriverWaitsThenSamplesOnceAfterSuspension() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        var waits = 0
        let sampler = PowerSampler(
            battery: FakeBattery(), store: fixture.store,
            now: { clock.date }, instant: { clock.instant },
            sleepUntil: { deadline in
                #expect(deadline == clock.instant.advanced(by: .seconds(900)))
                waits += 1
                switch waits {
                case 1: clock.advance(900)
                case 2: clock.advance(3_600)
                default: throw CancellationError()
                }
            }
        )

        await #expect(throws: CancellationError.self) {
            try await sampler.runPeriodicSampling { .ambientOff }
        }
        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, .periodic])
        #expect(samples.map(\.appLaunched) == [true, false])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [900, 4_500])
        #expect(samples.map(\.mode) == [.ambientOff, .ambientOff])
    }

    @Test func resolvesRealStationModes() {
        let now = PowerStoreFixture.date
        let duck = DuckModeStatus(on: true)
        let stoppedPrivate = PrivacySwitchStatus(ready: true, duck: duck, requested: nil, listeningStopped: true)
        let stale = PrivacySwitchStatus(ready: false, duck: duck, requested: nil)
        let media = MediaModeStatus(on: true, expires: now.addingTimeInterval(60))

        #expect(PowerMode.resolve(listening: .off, privacy: stoppedPrivate, media: media, now: now) == .privacy)
        #expect(PowerMode.resolve(listening: .listening, privacy: stale, media: media, now: now) == .media)
        #expect(PowerMode.resolve(listening: .elsewhere, media: media, now: now) == .ambientOff)
        #expect(PowerMode.resolve(listening: .paused, now: now) == .ambientOn)
        #expect(PowerMode.resolve(listening: .listening, media: media,
                                  now: now.addingTimeInterval(60)) == .ambientOn)
    }

    @Test(arguments: [-1.0, 1.1, Double.infinity, Double.nan])
    func invalidBatteryLevelsAreUnknown(level: Double) {
        let battery = PowerBatteryStatus(level: level, charging: .unknown, lowPowerMode: false, thermal: .unknown)
        #expect(battery.level == nil)
    }
}

extension PowerSamplerTests {
    @Test func retriesLaunchAfterAppendFails() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let blockedDirectory = fixture.directory.appendingPathComponent("blocked")
        try Data().write(to: blockedDirectory)
        let store = PowerTelemetryStore(directory: blockedDirectory)
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: store,
                                   now: { clock.date }, instant: { clock.instant })

        await #expect(throws: (any Error).self) { try await sampler.sample(.launch, mode: .ambientOn)?.value }
        try FileManager.default.removeItem(at: blockedDirectory)
        clock.advance(1)
        try await sampler.sample(.launch, mode: .ambientOn)?.value
        clock.advance(1)
        try await sampler.sample(.launch, mode: .privacy)?.value

        let samples = try await store.load(now: clock.date).value
        #expect(samples.map(\.appLaunched) == [true])
        #expect(samples.map(\.mode) == [.ambientOn])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [1])
    }

    @Test func recordsReturnToLaunchModeAfterDifferentForegroundMode() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: .ambientOn)?.value
        clock.advance(900)
        try await sampler.sample(.foreground, mode: .privacy)?.value
        clock.advance(900)
        try await sampler.sample(.modeChange, mode: .ambientOn)?.value
        clock.advance(2_700)
        try await sampler.sample(.periodic, mode: .ambientOn)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, nil, .modeChange, .periodic])
        #expect(samples.map(\.mode) == [.ambientOn, .privacy, .ambientOn, .ambientOn])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 900, 1_800, 4_500])
    }

    @Test func recordsReturnToLaunchModeAfterDifferentPeriodicMode() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: .ambientOn)?.value
        clock.advance(900)
        try await sampler.sample(.periodic, mode: .ambientOff)?.value
        clock.advance(900)
        try await sampler.sample(.modeChange, mode: .ambientOn)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, .periodic, .modeChange])
        #expect(samples.map(\.mode) == [.ambientOn, .ambientOff, .ambientOn])
    }

    @Test func skipsRepeatedModeChangeWhenRecordedModeIsUnchanged() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: .ambientOff)?.value
        clock.advance(900)
        try await sampler.sample(.modeChange, mode: .ambientOn)?.value
        clock.advance(900)
        try await sampler.sample(.modeChange, mode: .ambientOn)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, .modeChange])
        #expect(battery.reads == 2)
    }
}
