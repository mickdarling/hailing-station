import Foundation
import Testing
@testable import HailCore

@MainActor
struct PowerSamplerTests {
    private final class FakeClock {
        var date = PowerStoreFixture.date
        var instant = ContinuousClock.now

        func advance(_ seconds: Int) {
            date.addTimeInterval(Double(seconds))
            instant = instant.advanced(by: .seconds(seconds))
        }
    }

    private final class FakeBattery: PowerBatteryReading {
        var reads = 0

        func readBattery() -> PowerBatteryStatus {
            reads += 1
            return PowerBatteryStatus(level: 0.75, charging: .unplugged, lowPowerMode: true, thermal: .serious)
        }
    }

    @Test func recordsEventsAndKeepsASeparatePeriodicCadence() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store, now: { clock.date },
                                   instant: { clock.instant })

        try sampler.sample(.launch, mode: .ambientOff)
        try sampler.sample(.launch, mode: .ambientOff)
        clock.advance(1)
        try sampler.sample(.modeChange, mode: .ambientOn)
        try sampler.sample(.modeChange, mode: .ambientOn)
        clock.advance(1)
        try sampler.sample(.background, mode: .ambientOn)
        try sampler.sample(.background, mode: .ambientOn)
        clock.advance(897)
        try sampler.sample(.periodic, mode: .ambientOn)
        #expect(battery.reads == 3)
        clock.advance(1)
        try sampler.sample(.periodic, mode: .ambientOn)
        try sampler.sample(.periodic, mode: .ambientOn)
        clock.advance(1)
        try sampler.sample(.foreground, mode: .ambientOn)
        clock.advance(899)
        try sampler.sample(.periodic, mode: .ambientOn)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.trigger) == [.launch, .modeChange, .background, .periodic, .foreground, .periodic])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 1, 2, 900, 901, 1800])
        #expect(battery.reads == 6)
    }

    @Test func privateSamplesPersistOnlyTimestampModeAndBattery() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.launch, mode: .ambientOn)
        clock.advance(1)
        try sampler.sample(.modeChange, mode: .privacy)
        try sampler.sample(.modeChange, mode: .privacy)
        clock.advance(1)
        try sampler.sample(.modeChange, mode: .ambientOn)
        clock.advance(1)
        try sampler.sample(.modeChange, mode: .privacy)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.mode) == [.ambientOn, .privacy, .ambientOn, .privacy])
        let sample = try #require(samples.last)
        #expect(sample.batteryLevel == 0.75)
        #expect(sample.charging == .unplugged)
        #expect(sample.trigger == nil)
        #expect(sample.lowPowerMode == nil)
        #expect(sample.thermal == nil)

        let data = try Data(contentsOf: fixture.file)
        let archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let recorded = try #require(archive["samples"] as? [[String: Any]])
        for item in recorded where item["mode"] as? String == "privacy" {
            #expect(Set(item.keys) == ["timestamp", "mode", "batteryLevel", "charging"])
        }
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
        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.trigger) == [.periodic, .periodic])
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
    @Test func recordsReturnToLaunchModeAfterDifferentForegroundMode() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.launch, mode: .ambientOn)
        clock.advance(900)
        try sampler.sample(.foreground, mode: .privacy)
        clock.advance(900)
        try sampler.sample(.modeChange, mode: .ambientOn)
        clock.advance(2_700)
        try sampler.sample(.periodic, mode: .ambientOn)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.trigger) == [.launch, nil, .modeChange, .periodic])
        #expect(samples.map(\.mode) == [.ambientOn, .privacy, .ambientOn, .ambientOn])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 900, 1_800, 4_500])
    }

    @Test func recordsReturnToLaunchModeAfterDifferentPeriodicMode() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.launch, mode: .ambientOn)
        clock.advance(900)
        try sampler.sample(.periodic, mode: .ambientOff)
        clock.advance(900)
        try sampler.sample(.modeChange, mode: .ambientOn)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.trigger) == [.launch, .periodic, .modeChange])
        #expect(samples.map(\.mode) == [.ambientOn, .ambientOff, .ambientOn])
    }

    @Test func skipsRepeatedModeChangeWhenRecordedModeIsUnchanged() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.launch, mode: .ambientOff)
        clock.advance(900)
        try sampler.sample(.modeChange, mode: .ambientOn)
        clock.advance(900)
        try sampler.sample(.modeChange, mode: .ambientOn)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.trigger) == [.launch, .modeChange])
        #expect(battery.reads == 2)
    }
}
