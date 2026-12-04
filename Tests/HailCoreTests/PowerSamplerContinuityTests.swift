import Foundation
import Testing
@testable import HailCore

extension PowerSamplerTests {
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
