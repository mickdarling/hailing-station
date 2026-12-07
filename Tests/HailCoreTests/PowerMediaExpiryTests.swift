import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
extension PowerStationModeSnapshotTests {
    @Test(arguments: [false, true])
    func liveMediaExpiresInTelemetryWithoutAnOffNotice(privacy: Bool) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        try await withConnection { connection in
            try await connection.finishSnapshot(duckOn: privacy)
            let clock = PowerSamplerTests.FakeClock()
            let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: fixture.store,
                                       now: { clock.date }, instant: connection.clock.now)
            let events = PowerSamplingEvents(sampler: sampler)
            let expires = clock.date.addingTimeInterval(60)
            let live = MediaModeStatus(on: true, reason: "voice", expires: expires)
            try await connection.socket.push(.mediaMode(on: true, reason: "voice",
                                                        expires: Self.wallMilliseconds + 60_000))
            try await waitUntil { @MainActor in connection.media == live }
            let notice = try mediaNotice(for: connection)
            var expiry = PowerMediaExpiry()
            let initial = connection.clock.now()
            let scheduled = expiry.nextDeadline(for: [notice], wallNow: clock.date, instant: initial)
            let deadline = try #require(scheduled)
            #expect(deadline == initial + .seconds(60))
            let active = expiry.activeStatus(live, host: notice.host, generation: notice.generation, at: initial)
            let before = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                               privacy: (connection.duck, nil), media: active)
            #expect(before.mode == (privacy ? .privacy : .media))
            try await events.observeMode(before.mode).sample?.value

            clock.advance(60)
            connection.clock.advance(by: .seconds(60))
            _ = expiry.nextDeadline(for: [notice], wallNow: clock.date, instant: deadline, timerFired: true)
            #expect(connection.media == live)
            #expect(connection.read(at: clock.date).mode == (privacy ? .privacy : .media))
            let expired = expiry.activeStatus(live, host: notice.host, generation: notice.generation, at: deadline)
            let after = StationPowerMode.read(at: clock.date, ambientOn: true, ready: true,
                                              privacy: (connection.duck, nil), media: expired)
            #expect(after.mode == (privacy ? .privacy : .ambientOn))
            try await events.observeMode(after.mode).sample?.value
            let samples = try await fixture.store.load(now: clock.date).value
            #expect(samples.map(\.mode) == (privacy ? [.privacy] : [.media, .ambientOn]))
        }
    }

    @Test(arguments: [-3_600.0, 3_600.0])
    func mediaExpiresOnTheMonotonicDeadlineAfterAWallClockStep(step: TimeInterval) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        try await withConnection { connection in
            try await connection.finishSnapshot(media: .mediaMode(on: true, expires: Self.wallMilliseconds + 60_000))
            let start = connection.clock.now()
            let expected = start + .seconds(60)
            let clock = PowerSamplerTests.FakeClock()
            let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: fixture.store,
                                       now: { clock.date }, instant: connection.clock.now)
            let events = PowerSamplingEvents(sampler: sampler)
            var expiry = PowerMediaExpiry()
            let notice = try mediaNotice(for: connection)

            #expect(expiry.nextDeadline(for: [notice], wallNow: clock.date, instant: start) == expected)
            try await events.observeMode(connection.read(at: clock.date).mode).sample?.value
            #expect(try await fixture.store.load(now: clock.date).value.map(\.mode) == [.media])
            clock.date.addTimeInterval(step)
            for elapsed in [10.0, 49.0] {
                connection.clock.advance(by: .seconds(elapsed))
                clock.date.addTimeInterval(elapsed)
                #expect(try mediaNotice(for: connection) == notice)
                let deadline = expiry.nextDeadline(for: [notice], wallNow: clock.date, instant: connection.clock.now())
                #expect(deadline == expected)
                #expect(connection.read(at: clock.date).mode == .media)
                #expect(events.observeMode(connection.read(at: clock.date).mode).sample == nil)
            }

            connection.clock.advance(by: .seconds(1))
            clock.date.addTimeInterval(1)
            #expect(connection.clock.now() == expected)
            #expect(connection.media == MediaModeStatus(on: false))
            #expect(expiry.nextDeadline(for: [], wallNow: clock.date, instant: expected, timerFired: true) == nil)
            let write = try #require(events.observeMode(connection.read(at: clock.date).mode).sample)
            try await write.value
            #expect(try await fixture.store.load(now: clock.date).value.last?.mode == .ambientOn)
        }
    }

    @Test func aStillActiveNoticeGetsOnlyOneBoundedRecheck() async throws {
        try await withConnection { connection in
            try await connection.finishSnapshot(media: .mediaMode(on: true, expires: Self.wallMilliseconds + 60_000))
            let notice = try mediaNotice(for: connection)
            var expiry = PowerMediaExpiry()
            // The wall clock stepped between receipt by the store and the first telemetry read.
            let wall = PowerStoreFixture.date.addingTimeInterval(5)
            let first = connection.clock.now() + .seconds(55)
            #expect(expiry.nextDeadline(for: [notice], wallNow: wall, instant: connection.clock.now()) == first)

            connection.clock.advance(by: .seconds(55))
            #expect(try mediaNotice(for: connection) == notice)
            let retry = expiry.nextDeadline(for: [notice], wallNow: wall, instant: first, timerFired: true)
            #expect(retry == first + .seconds(1))
            #expect(expiry.nextDeadline(for: [notice], wallNow: wall, instant: first) == retry)

            connection.clock.advance(by: .seconds(1))
            #expect(try mediaNotice(for: connection) == notice)
            let second = connection.clock.now()
            #expect(expiry.nextDeadline(for: [notice], wallNow: wall, instant: second, timerFired: true) == nil)
            #expect(expiry.nextDeadline(for: [notice], wallNow: wall, instant: second) == nil)
            #expect(connection.read(at: wall).mode == .media)
        }
    }

    private func mediaNotice(for connection: Connection) throws -> PowerMediaExpiry.Notice {
        let media = try #require(connection.media)
        let snapshot = try #require(connection.store.snapshots[connection.host])
        return try #require(PowerMediaExpiry.Notice(host: connection.host, generation: snapshot.connectionGeneration,
                                                   status: media))
    }
}
