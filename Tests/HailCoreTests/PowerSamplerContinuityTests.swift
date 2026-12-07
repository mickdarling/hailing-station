import Foundation
import Testing
@testable import HailCore

extension PowerSamplerTests {
    @Test(arguments: PowerMode.allCases, [1.0, 1_800.0])
    func replayedLaunchKeepsAFullHourOfUnpluggedTime(mode: PowerMode, replayAt: TimeInterval) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: mode)?.value
        clock.advance(0.25)
        try await sampler.sample(.foreground, mode: mode)?.value
        clock.advance(replayAt - 0.25)
        try await sampler.sample(.launch, mode: mode)?.value
        clock.advance(3_600 - replayAt)
        battery.level = 0.70
        try await sampler.sample(.periodic, mode: mode)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.appLaunched) == [true, false, false])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 0.25, 3_600])
        #expect(battery.reads == 3)
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let estimate = try #require(rollup.estimates.first { $0.mode == mode })
        #expect(estimate.unpluggedHours * 3_600 == 3_600)
        #expect(abs((try #require(estimate.percentPerHour)) - 5) < 0.000_001)
    }

    @Test func newSamplerRecordsLaunchAndExcludesTheRestartGap() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let first = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                 now: { clock.date }, instant: { clock.instant })
        try await first.sample(.launch, mode: .privacy)?.value
        clock.advance(900)
        try await first.sample(.periodic, mode: .privacy)?.value

        clock.advance(1_800)
        let second = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                  now: { clock.date }, instant: { clock.instant })
        try await second.sample(.launch, mode: .privacy)?.value
        clock.advance(900)
        try await second.sample(.periodic, mode: .privacy)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.appLaunched) == [true, false, true, false])
        #expect(samples.map { $0.timestamp.timeIntervalSince(PowerStoreFixture.date) } == [0, 900, 2_700, 3_600])
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let privacy = try #require(rollup.estimates.first { $0.mode == .privacy })
        #expect(privacy.unpluggedHours * 3_600 == 1_800)
        #expect(privacy.percentPerHour == nil)
    }

    @Test func privateSamplesPersistOnlyTimestampModeBatteryAndLaunchFlag() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: .ambientOn)?.value
        clock.advance(1)
        try await sampler.sample(.modeChange, mode: .privacy)?.value
        try await sampler.sample(.modeChange, mode: .privacy)?.value
        clock.advance(1)
        try await sampler.sample(.modeChange, mode: .ambientOn)?.value
        clock.advance(1)
        try await sampler.sample(.modeChange, mode: .privacy)?.value

        let samples = try await fixture.store.load(now: clock.date).value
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

    @Test func privacyLaunchStartsAFullHourOfUnpluggedReadings() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: .privacy)?.value
        for level in [0.74, 0.73, 0.72, 0.71] {
            clock.advance(900)
            battery.level = level
            try await sampler.sample(.periodic, mode: .privacy)?.value
        }

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.batteryLevel) == [0.75, 0.74, 0.73, 0.72, 0.71])
        #expect(samples.map(\.appLaunched) == [true, false, false, false, false])
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let privacy = try #require(rollup.estimates.first { $0.mode == .privacy })
        #expect(privacy.unpluggedHours * 60 == 60)
        #expect(abs((try #require(privacy.percentPerHour)) - 4) < 0.000_001)
    }

    @Test func skipsDuplicateForegroundAcrossASameModePeriodicReading() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: .ambientOn)?.value
        clock.advance(899)
        try await sampler.sample(.foreground, mode: .ambientOn)?.value
        clock.advance(1)
        try await sampler.sample(.periodic, mode: .ambientOn)?.value
        try await sampler.sample(.foreground, mode: .ambientOn)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, .foreground, .periodic])
        #expect(battery.reads == 3)
    }

    @Test func recordsForegroundReturnAfterPrivacyInsideTheDuplicateWindow() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let battery = FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.launch, mode: .ambientOn)?.value
        clock.advance(1)
        try await sampler.sample(.foreground, mode: .ambientOn)?.value
        try await sampler.sample(.modeChange, mode: .privacy)?.value
        clock.advance(1)
        try await sampler.sample(.foreground, mode: .ambientOn)?.value
        try await sampler.sample(.foreground, mode: .ambientOn)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.trigger) == [.launch, .foreground, nil, .foreground])
        #expect(samples.map(\.mode) == [.ambientOn, .ambientOn, .privacy, .ambientOn])
        #expect(battery.reads == 4)
    }

    @Test(arguments: [-1_800.0, 5_400.0])
    func wallClockChangesDoNotCreditTimeBetweenReadings(wallChange: TimeInterval) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = FakeClock()
        let sampler = PowerSampler(battery: FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })

        try await sampler.sample(.background, mode: .ambientOn)?.value
        clock.advance(1)
        clock.date.addTimeInterval(wallChange)
        try await sampler.sample(.foreground, mode: .ambientOn)?.value
        clock.advance(3_600)
        try await sampler.sample(.periodic, mode: .ambientOn)?.value

        let samples = try await fixture.store.load(now: clock.date).value
        let rollup = PowerRollup(samples: samples, now: clock.date)
        let ambient = try #require(rollup.estimates.first { $0.mode == .ambientOn })
        #expect(ambient.unpluggedHours == 0)
        #expect(ambient.percentPerHour == nil)
    }
}
