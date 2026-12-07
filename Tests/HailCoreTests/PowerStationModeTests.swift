import Foundation
import Testing
@testable import HailCore

@MainActor
struct PowerStationModeTests {
    @Test(arguments: [true, false])
    func pendingPrivacyExitStaysPrivateUntilTheHostConfirms(confirmed: Bool) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = PowerSamplerTests.FakeClock()
        let battery = PowerSamplerTests.FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })
        let events = PowerSamplingEvents(sampler: sampler)
        let privateNotice = DuckModeStatus(on: true)
        let initial = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                            privacy: (privateNotice, nil), mediaOn: true)
        try await events.observeMode(initial.mode, expiration: initial.privacyExpiration).sample?.value

        clock.advance(1)
        let request = PrivacyRequest(on: false, at: clock.date)
        let pending = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                            privacy: (privateNotice, request), mediaOn: true)
        #expect(events.observeMode(pending.mode, expiration: pending.privacyExpiration).sample == nil)
        try await sampler.sample(.foreground, mode: pending.mode)?.value
        try expectPrivateSample(in: fixture)

        clock.advance(1)
        let settled = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                            privacy: (DuckModeStatus(on: !confirmed), nil), mediaOn: true)
        try await events.observeMode(settled.mode, expiration: settled.privacyExpiration).sample?.value
        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.mode) == (confirmed ? [.privacy, .privacy, .media] : [.privacy, .privacy]))
        #expect(samples.compactMap(\.trigger) == (confirmed ? [.modeChange] : []))
    }

    @Test func noOffConfirmationKeepsAllOtherStationInputsPrivate() {
        let now = PowerStoreFixture.date
        let off = DuckModeStatus(on: false)
        let lapsed = DuckModeStatus(on: true, expires: now)
        let pendingOn = PrivacyRequest(on: true, at: now)
        let timedOutOff = PrivacyRequest(on: false, at: now.addingTimeInterval(-11))
        let unconfirmed: [(Bool, (DuckModeStatus?, PrivacyRequest?))] = [
            (true, (off, pendingOn)), (true, (off, timedOutOff)), (true, (nil, nil)),
            (false, (off, nil)), (true, (lapsed, nil))
        ]
        for (ready, privacy) in unconfirmed {
            let reading = StationPowerMode.read(at: now, ambientOn: true, ready: ready,
                                                privacy: privacy, mediaOn: true)
            #expect(reading.mode == .privacy)
        }
    }

    @Test func displayTimeoutKeepsAnUnresolvedPrivacyEntryPrivateUntilAConfirmedExit() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = PowerSamplerTests.FakeClock()
        let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })
        let events = PowerSamplingEvents(sampler: sampler)
        let off = DuckModeStatus(on: false)
        let initial = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                            privacy: (off, nil), mediaOn: false)
        try await events.observeMode(initial.mode).sample?.value
        clock.advance(1)
        let request = PrivacyRequest(on: true, at: clock.date)
        let pending = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                            privacy: (off, request), mediaOn: false)
        #expect(pending.mode == .privacy)
        #expect(pending.privacyExpiration == nil)
        try await events.observeMode(pending.mode).sample?.value

        clock.advance(PrivacySwitchStatus.pendingTimeout + 1)
        let display = PrivacySwitchStatus(ready: true, duck: off, requested: request, now: clock.date)
        #expect(display.shown == .confirmedNotPrivate)
        let timedOut = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                             privacy: (off, request), mediaOn: false)
        try await sampler.sample(.foreground, mode: timedOut.mode)?.value
        try expectPrivateSample(in: fixture)

        clock.advance(1)
        let confirmed = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                              privacy: (DuckModeStatus(on: true), nil), mediaOn: false)
        try await sampler.sample(.background, mode: confirmed.mode)?.value
        try expectPrivateSample(in: fixture)

        clock.advance(1)
        let exited = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                           privacy: (off, nil), mediaOn: true)
        try await events.observeMode(exited.mode).sample?.value
        let samples = try await fixture.store.load(now: clock.date).value
        #expect(samples.map(\.mode) == [.ambientOn, .privacy, .privacy, .privacy, .media])
        #expect(samples.map(\.trigger) == [.launch, nil, nil, nil, .modeChange])
    }

    @Test func unchangedPrivacyDictionaryWritesDoNotSubmitSamplesOrRearmExpiration() async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let clock = PowerSamplerTests.FakeClock()
        let battery = PowerSamplerTests.FakeBattery()
        let sampler = PowerSampler(battery: battery, store: fixture.store,
                                   now: { clock.date }, instant: { clock.instant })
        let events = PowerSamplingEvents(sampler: sampler)
        let off = DuckModeStatus(on: false)
        let host = "selected"
        let binding = AmbientAudioBinding(hostID: host, targetID: "synthetic", connectionGeneration: UUID(),
                                          selection: 0)
        let expiry = PowerMediaExpiry.Deadline(binding: binding, instant: clock.instant + .seconds(60))
        var privacyLocal = [host: PrivacySwitchLocal(listeningStopped: true)]
        let initial = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                            privacy: (off, privacyLocal[host]?.request),
                                            mediaOn: true, mediaExpiry: expiry)
        let update = events.observeMode(initial.mode, expiration: initial.privacyExpiration)
        #expect(initial.mediaExpiry == expiry)
        #expect(update.expiration == .unchanged)
        try await update.sample?.value

        for _ in 0..<5 {
            privacyLocal[host]?.listeningStopped = false
            clock.advance(1)
            let reading = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                                privacy: (off, privacyLocal[host]?.request),
                                                mediaOn: true, mediaExpiry: expiry)
            let unchanged = events.observeMode(reading.mode, expiration: reading.privacyExpiration)
            #expect(reading.mediaExpiry == expiry)
            #expect(unchanged.sample == nil)
            #expect(unchanged.expiration == .unchanged)
        }
        let expiration = clock.date.addingTimeInterval(60)
        let later = expiration.addingTimeInterval(60)
        let rescheduled = events.observeMode(.media, expiration: later, scheduledExpiration: expiration)
        #expect(rescheduled.expiration == .replace(later))
        #expect(rescheduled.sample == nil)
        #expect(events.observeMode(.media, expiration: later).expiration == .replace(later))
        #expect(events.observeMode(.media, scheduledExpiration: later).expiration == .replace(nil))
        #expect(battery.reads == 1)
        #expect(try await fixture.store.load(now: clock.date).value.map(\.mode) == [.media])
    }

    private func expectPrivateSample(in fixture: PowerStoreFixture) throws {
        let data = try Data(contentsOf: fixture.file)
        let archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(archive["samples"] as? [[String: Any]])
        let sample = try #require(rows.last)
        #expect(sample["mode"] as? String == "privacy")
        #expect(sample["appLaunched"] as? Bool == false)
        #expect(Set(sample.keys) == ["timestamp", "mode", "batteryLevel", "charging", "appLaunched"])
    }
}
