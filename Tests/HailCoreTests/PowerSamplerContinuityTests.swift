import Foundation
import Testing
@testable import HailCore

extension PowerSamplerTests {
    @Test(arguments: PowerMode.allCases, [1.0, 1_800.0])
    func replayedLaunchKeepsAFullHourOfUnpluggedTime(mode: PowerMode, replayAt: TimeInterval) throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.launch, mode: mode)
        clock.advance(0.25)
        try sampler.sample(.foreground, mode: mode)
        clock.advance(replayAt - 0.25)
        try sampler.sample(.launch, mode: mode)
        clock.advance(3_600 - replayAt)
        battery.level = 0.70
        try sampler.sample(.periodic, mode: mode)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.appLaunched) == [true, false, false])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 0.25, 3_600])
        #expect(battery.reads == 3)
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let estimate = try #require(rollup.estimates.first { $0.mode == mode })
        #expect(estimate.unpluggedHours * 3_600 == 3_600)
        #expect(abs((try #require(estimate.percentPerHour)) - 5) < 0.000_001)
    }

    @Test func newSamplerRecordsLaunchAndExcludesTheRestartGap() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let first = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                 now: { clock.date }, instant: { clock.instant })
        try first.sample(.launch, mode: .privacy)
        clock.advance(900)
        try first.sample(.periodic, mode: .privacy)

        clock.advance(1_800)
        let second = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                  now: { clock.date }, instant: { clock.instant })
        try second.sample(.launch, mode: .privacy)
        clock.advance(900)
        try second.sample(.periodic, mode: .privacy)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.appLaunched) == [true, false, true, false])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 900, 2_700, 3_600])
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let privacy = try #require(rollup.estimates.first { $0.mode == .privacy })
        #expect(privacy.unpluggedHours * 3_600 == 1_800)
        #expect(privacy.percentPerHour == nil)
    }

    @Test func privateSamplesPersistOnlyTimestampModeBatteryAndLaunchFlag() throws {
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
        #expect(!sample.appLaunched)
        #expect(sample.trigger == nil)
        #expect(sample.lowPowerMode == nil)
        #expect(sample.thermal == nil)

        let data = try Data(contentsOf: fixture.file)
        let archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let recorded = try #require(archive["samples"] as? [[String: Any]])
        for item in recorded where item["mode"] as? String == "privacy" {
            #expect(Set(item.keys) == ["timestamp", "mode", "batteryLevel", "charging", "appLaunched"])
            #expect(item["appLaunched"] as? Bool == false)
        }
    }

    @Test func privacyLaunchStartsAFullHourOfUnpluggedReadings() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.launch, mode: .privacy)
        for level in [0.74, 0.73, 0.72, 0.71] {
            clock.advance(900)
            battery.level = level
            try sampler.sample(.periodic, mode: .privacy)
        }

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.batteryLevel) == [0.75, 0.74, 0.73, 0.72, 0.71])
        #expect(samples.map(\.appLaunched) == [true, false, false, false, false])
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let privacy = try #require(rollup.estimates.first { $0.mode == .privacy })
        #expect(privacy.unpluggedHours * 60 == 60)
        #expect(abs((try #require(privacy.percentPerHour)) - 4) < 0.000_001)
    }

    @Test func skipsDuplicateForegroundAcrossASameModePeriodicReading() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.launch, mode: .ambientOn)
        clock.advance(899)
        try sampler.sample(.foreground, mode: .ambientOn)
        clock.advance(1)
        try sampler.sample(.periodic, mode: .ambientOn)
        try sampler.sample(.foreground, mode: .ambientOn)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.trigger) == [.launch, .foreground, .periodic])
        #expect(battery.reads == 3)
    }

    @Test func recordsForegroundReturnAfterPrivacyInsideTheDuplicateWindow() throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.foreground, mode: .ambientOn)
        try sampler.sample(.modeChange, mode: .privacy)
        clock.advance(1)
        try sampler.sample(.foreground, mode: .ambientOn)
        try sampler.sample(.foreground, mode: .ambientOn)

        let samples = try fixture.store.load(now: clock.date)
        #expect(samples.map(\.trigger) == [.foreground, nil, .foreground])
        #expect(samples.map(\.mode) == [.ambientOn, .privacy, .ambientOn])
        #expect(battery.reads == 3)
    }

    @Test(arguments: [-1_800.0, 5_400.0])
    func wallClockChangesDoNotCreditTimeBetweenReadings(wallChange: TimeInterval) throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try sampler.sample(.background, mode: .ambientOn)
        clock.advance(1)
        clock.date.addTimeInterval(wallChange)
        try sampler.sample(.foreground, mode: .ambientOn)
        clock.advance(3_600)
        try sampler.sample(.periodic, mode: .ambientOn)

        let samples = try fixture.store.load(now: clock.date)
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let ambient = try #require(rollup.estimates.first { $0.mode == .ambientOn })
        #expect(ambient.unpluggedHours == 0)
        #expect(ambient.percentPerHour == nil)
    }
}
