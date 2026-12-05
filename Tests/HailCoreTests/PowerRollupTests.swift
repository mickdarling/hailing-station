import Foundation
import Testing
@testable import HailCore

struct PowerRollupTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func estimatesWeightedDrainForTheModeBeforeEachBoundary() throws {
        let samples = [
            sample(-165, 0.90), sample(-150, 0.88), sample(-105, 0.84, mode: .privacy),
            sample(-45, 0.81, mode: .privacy), sample(-15, 0.80, mode: .ambientOff),
            sample(0, 0.80, mode: .ambientOff)
        ]
        let rollup = PowerRollup(samples: Array(samples.reversed()), now: now)
        let ambient = try estimate(.ambientOn, in: rollup)
        let privacy = try estimate(.privacy, in: rollup)
        let off = try estimate(.ambientOff, in: rollup)

        #expect(ambient.unpluggedHours == 1)
        #expect(abs((try #require(ambient.percentPerHour)) - 6) < 0.000_001)
        #expect(privacy.unpluggedHours == 1.5)
        #expect(abs((try #require(privacy.percentPerHour)) - (4 / 1.5)) < 0.000_001)
        #expect(off.unpluggedHours == 0.25)
        #expect(off.percentPerHour == nil)
    }

    @Test func creditsPrivacyOnlyUntilTheReturnToAmbientOn() throws {
        let samples = [sample(-75, 0.90), sample(-60, 0.89, mode: .privacy), sample(-45, 0.88), sample(0, 0.85)]
        let rollup = PowerRollup(samples: samples, now: now)
        let ambient = try estimate(.ambientOn, in: rollup)
        let privacy = try estimate(.privacy, in: rollup)

        #expect(ambient.unpluggedHours * 60 == 60)
        #expect(privacy.unpluggedHours * 60 == 15)
    }

    @Test func excludesNinetyMinutesBeforeLaunchFromTheSummary() throws {
        let samples = [sample(-90, 0.90), sample(0, 0.81, trigger: .launch)]
        let rollup = PowerRollup(samples: samples, now: now)
        let ambient = try estimate(.ambientOn, in: rollup)

        #expect(ambient.unpluggedHours == 0)
        #expect(ambient.percentPerHour == nil)
        #expect(PowerSummaryText.render(rollup).contains("Ambient on: not enough data (0.0 hours unplugged)"))
    }

    @Test func creditsBackgroundToForegroundWithinTheSameProcess() throws {
        let samples = [sample(-90, 0.90, trigger: .background), sample(0, 0.81, trigger: .foreground)]
        let ambient = try estimate(.ambientOn, in: PowerRollup(samples: samples, now: now))

        #expect(ambient.unpluggedHours == 1.5)
        #expect(abs((try #require(ambient.percentPerHour)) - 6) < 0.000_001)
    }

    @Test func privateLaunchCannotCreditARestartGapAfterReload() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let before = sample(-90, 0.90)
        let launch = sample(0, 0.81, mode: .privacy, trigger: .launch)
        try await fixture.store.append(before, now: before.timestamp).value
        try await fixture.store.enqueue { try $0.append(launch, now: now, startsNewTimeline: true) }.value

        let reopened = PowerTelemetryStore(directory: fixture.directory)
        let samples = try await reopened.load(now: now).value
        #expect(samples.map(\.mode) == [.ambientOn, .privacy])
        #expect(samples.map(\.trigger) == [.periodic, nil])
        let recordedLaunch = try #require(samples.last)
        #expect(recordedLaunch.timestamp == now)
        #expect(recordedLaunch.batteryLevel == 0.81)
        #expect(recordedLaunch.charging == .unplugged)
        #expect(recordedLaunch.appLaunched)
        #expect(recordedLaunch.lowPowerMode == nil)
        #expect(recordedLaunch.thermal == nil)

        let data = try Data(contentsOf: fixture.file)
        let archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(archive["samples"] as? [[String: Any]])
        let launchRow = try #require(rows.last)
        #expect(Set(launchRow.keys) == ["timestamp", "mode", "batteryLevel", "charging", "appLaunched"])
        #expect(launchRow["appLaunched"] as? Bool == true)

        let rollup = PowerRollup(samples: samples, now: now)
        #expect(rollup.estimates.allSatisfy { $0.unpluggedHours == 0 && $0.percentPerHour == nil })
    }

    @Test func privacyLaunchPreventsReversingRecordingOrderAfterRollback() {
        let samples = [sample(0, 0.81), sample(-90, 0.90, mode: .privacy, trigger: .launch)]
        let rollup = PowerRollup(samples: samples, now: now)

        #expect(rollup.estimates.allSatisfy { $0.unpluggedHours == 0 && $0.percentPerHour == nil })
    }

    @Test func rollbackDoesNotReorderSamplesOrBridgeAcrossALaunch() throws {
        let samples = [sample(-120, 0.90), sample(-30, 0.81), sample(-90, 0.87, trigger: .launch), sample(0, 0.78)]
        let ambient = try estimate(.ambientOn, in: PowerRollup(samples: samples, now: now))

        #expect(ambient.unpluggedHours == 3)
        #expect(abs((try #require(ambient.percentPerHour)) - 6) < 0.000_001)
    }

    @Test func excludesIntervalsOnBothSidesOfUnusableSamples() throws {
        let samples = [
            sample(-390, 0.90), sample(-375, 0.89, charging: .charging), sample(-360, 0.88),
            sample(-345, 0.87, charging: .full), sample(-330, 0.86),
            sample(-315, 0.85, charging: .unknown), sample(-300, 0.84),
            sample(-285, nil), sample(-270, 0.82),
            sample(-255, 0.83), sample(-134, 0.82),
            sample(-74, 0.82)
        ]
        let ambient = try estimate(.ambientOn, in: PowerRollup(samples: samples, now: now))
        #expect(ambient.unpluggedHours == 1)
        #expect(ambient.percentPerHour == 0)
    }

    @Test func requiresBothEndpointsInsideSevenDaysAndAcceptsATwoHourGap() throws {
        let week = 7 * 24 * 60
        let samples = [
            sample(-week - 30, 0.95), sample(-week, 0.90), sample(-week + 120, 0.80),
            sample(-10, 0.71), sample(20, 0.69)
        ]
        let ambient = try estimate(.ambientOn, in: PowerRollup(samples: samples, now: now))
        #expect(ambient.unpluggedHours == 2)
        #expect(abs((try #require(ambient.percentPerHour)) - 5) < 0.000_001)
    }

    @Test func summaryContainsOnlyTheDeterministicDateRangeAndModeEstimates() {
        let samples = [sample(-90, 0.90), sample(-30, 0.84, mode: .privacy),
                       sample(0, 0.83, mode: .privacy)]
        let summary = PowerSummaryText.render(PowerRollup(samples: samples, now: now))
        #expect(summary == """
            Power summary (UTC): 2027-01-08 to 2027-01-15
            Ambient on: 6.0%/hour (1.0 hours unplugged)
            Ambient off: not enough data (0.0 hours unplugged)
            Privacy: not enough data (0.5 hours unplugged)
            Media: not enough data (0.0 hours unplugged)
            """)
    }

    private func sample(_ minutes: Int, _ level: Double?, mode: PowerMode = .ambientOn,
                        charging: PowerSample.ChargingState = .unplugged,
                        trigger: PowerSample.Trigger = .periodic) -> PowerSample {
        PowerStoreFixture.sample(at: now.addingTimeInterval(Double(minutes) * 60), level: level,
                                 mode: mode, charging: charging, trigger: trigger)
    }

    private func estimate(_ mode: PowerMode, in rollup: PowerRollup) throws -> PowerRollup.ModeEstimate {
        try #require(rollup.estimates.first { $0.mode == mode })
    }
}
