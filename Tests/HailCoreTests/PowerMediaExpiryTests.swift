import Foundation
import HailProtocol
import Observation
import Synchronization
import Testing
@testable import HailCore

@MainActor
extension PowerStationModeSnapshotTests {
    @Test(arguments: [false, true], [-3_600.0, 3_600.0])
    func mediaExpiresOnTheMonotonicDeadlineAfterAWallClockStep(fromSnapshot: Bool, step: TimeInterval) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        try await withConnection { connection in
            let start = connection.clock.now()
            let deadline = start + .seconds(60)
            try await startTimedMedia(connection, fromSnapshot: fromSnapshot, duckOn: true)
            #expect(connection.store.mediaDeadline(for: connection.host) == deadline)

            // Step the wall clock between receipt and the first telemetry read.
            let clock = PowerSamplerTests.FakeClock()
            clock.date.addTimeInterval(step)
            let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: fixture.store,
                                       now: { clock.date }, instant: connection.clock.now)
            let events = PowerSamplingEvents(sampler: sampler)
            let privateMode = connection.read(at: clock.date)
            #expect(privateMode.mode == .privacy)
            #expect(privateMode.mediaExpiry?.instant == deadline)
            try await events.observeMode(privateMode.mode).sample?.value

            try await setDuckMode(on: false, for: connection)
            let initial = connection.read(at: clock.date)
            #expect(initial.mode == .media)
            let expiry = try #require(initial.mediaExpiry)
            #expect(expiry.instant == deadline)
            try await events.observeMode(initial.mode).sample?.value

            try await expectTimerWake(expiry, connection: connection, wall: clock, events: events)
            #expect(connection.media == (fromSnapshot ? MediaModeStatus(on: false) : timedMediaStatus))
            let expired = connection.read(at: clock.date)
            #expect(expired.mode == .ambientOn)

            try await setDuckMode(on: true, for: connection)
            #expect(connection.read(at: clock.date).mode == .privacy)
            try await events.observeMode(connection.read(at: clock.date).mode).sample?.value
            try await expectMediaTransition(in: fixture, at: clock.date)
        }
    }

    @Test(arguments: [-5_000, 5_000] as [Int64])
    func liveMediaDeadlineTracksReceiptAndIdenticalRefresh(wallStep: Int64) async throws {
        let wall = Mutex(Self.wallMilliseconds)
        try await withConnection(wallNow: { wall.withLock { $0 } }, { connection in
            let start = connection.clock.now()
            let firstDeadline = start + .seconds(60)
            try await startTimedMedia(connection, fromSnapshot: false)
            #expect(connection.store.mediaDeadline(for: connection.host) == firstDeadline)
            let outgoing = await connection.socket.outgoing
            let revision = connection.store.proactivePolicyRevision

            connection.clock.advance(by: .seconds(10))
            wall.withLock { $0 += 10_000 + wallStep }
            #expect(connection.store.mediaDeadline(for: connection.host) == firstDeadline)

            let invalidated = Mutex(false)
            withObservationTracking {
                _ = connection.read()
            } onChange: {
                invalidated.withLock { $0 = true }
            }
            try await connection.socket.push(timedMediaNotice)
            try await waitUntil { @MainActor in connection.store.proactivePolicyRevision == revision + 1 }

            let refreshed = firstDeadline - .milliseconds(wallStep)
            #expect(invalidated.withLock { $0 })
            #expect(connection.store.mediaDeadline(for: connection.host) == refreshed)
            #expect(connection.read().mediaExpiry?.instant == refreshed)
            connection.clock.advance(by: .seconds(60))
            #expect(connection.read().mode == .ambientOn)
            #expect(connection.media == timedMediaStatus)
            #expect(await connection.socket.outgoing == outgoing)
        })
    }

    @Test(arguments: [false, true])
    func untimedMediaOrOffClearsADeadline(on: Bool) async throws {
        try await withConnection { connection in
            try await startTimedMedia(connection, fromSnapshot: false)
            #expect(connection.store.mediaDeadline(for: connection.host) != nil)
            let status = MediaModeStatus(on: on, reason: "voice")
            try await connection.socket.push(.mediaMode(on: on, reason: status.reason))
            try await waitUntil { @MainActor in connection.media == status }
            #expect(connection.store.mediaDeadline(for: connection.host) == nil)
            connection.clock.advance(by: .seconds(60))
            #expect(connection.media == status)
            #expect(connection.read().mode == (on ? .media : .ambientOn))
        }
    }

    @Test(arguments: [false, true])
    func disconnectOrRemovalClearsLiveMediaDeadline(remove: Bool) async throws {
        try await withConnection { connection in
            try await startTimedMedia(connection, fromSnapshot: false)
            let expiry = try #require(connection.read().mediaExpiry)
            let sleeper = PowerMediaTimerSleeper(clock: connection.clock)
            defer { sleeper.finish() }
            let timer = PowerMediaExpiry(sleep: sleeper.sleep)
            timer.update([expiry], at: connection.clock.now()) { _ in
                Issue.record("The retired timer re-fired the sampler")
            }
            let retired = try #require(timer.armed?.task)
            try await waitUntil { @MainActor in !sleeper.deadlines.isEmpty }
            try #require(sleeper.deadlines == [expiry.instant])
            if remove {
                await connection.store.remove(connection.host)
            } else {
                await connection.store.disconnect(connection.host)
            }
            #expect(connection.store.mediaDeadline(for: connection.host) == nil)
            #expect(connection.media == nil)
            let current = connection.read()
            #expect(current.mode == .privacy)
            #expect(current.mediaExpiry == nil)
            timer.update(current.mediaExpiry.map { [$0] } ?? [], at: connection.clock.now()) { _ in
                Issue.record("A disconnected host armed the timer")
            }
            #expect(timer.armed == nil)
            #expect(retired.isCancelled)
            sleeper.advance(by: .seconds(60))
            await retired.value
        }
    }

    private func expectTimerWake(
        _ expiry: PowerMediaExpiry.Deadline, connection: Connection, wall: PowerSamplerTests.FakeClock,
        events: PowerSamplingEvents
    ) async throws {
        let sleeper = PowerMediaTimerSleeper(clock: connection.clock)
        defer { sleeper.finish() }
        let timer = PowerMediaExpiry(sleep: sleeper.sleep)
        var sample: Task<Void, any Error>?
        timer.update([expiry], at: connection.clock.now()) { _ in
            sample = events.observeMode(connection.read(at: wall.date).mode).sample
        }
        let wake = try #require(timer.armed?.task)
        try await waitUntil { @MainActor in !sleeper.deadlines.isEmpty }
        try #require(sleeper.deadlines == [expiry.instant])

        wall.date.addTimeInterval(59)
        sleeper.advance(by: .seconds(59))
        #expect(sleeper.deadlines == [expiry.instant])
        #expect(sample == nil)

        wall.date.addTimeInterval(1)
        sleeper.advance(by: .seconds(1))
        await wake.value
        let writtenSample = try #require(sample)
        try await writtenSample.value
        #expect(timer.armed == nil)
    }

    private var timedMediaNotice: ControlPayload {
        .mediaMode(on: true, reason: "voice", expires: Self.wallMilliseconds + 60_000)
    }

    private var timedSnapshotNotice: ControlPayload {
        .mediaMode(on: true, expires: Self.wallMilliseconds + 60_000)
    }

    private var timedMediaStatus: MediaModeStatus {
        MediaModeStatus(on: true, reason: "voice", expires: PowerStoreFixture.date.addingTimeInterval(60))
    }

    private func startTimedMedia(_ connection: Connection, fromSnapshot: Bool, duckOn: Bool = false) async throws {
        let snapshot = fromSnapshot ? timedSnapshotNotice : .mediaMode(on: false)
        try await connection.finishSnapshot(duckOn: duckOn, media: snapshot)
        if !fromSnapshot {
            try await connection.socket.push(timedMediaNotice)
            try await waitUntil { @MainActor in connection.media == timedMediaStatus }
        }
    }

    private func setDuckMode(on: Bool, for connection: Connection) async throws {
        try await connection.socket.push(.duckMode(on: on))
        try await waitUntil { @MainActor in connection.duck?.on == on }
    }

    private func expectMediaTransition(in fixture: PowerStoreFixture, at now: Date) async throws {
        #expect(try await fixture.store.load(now: now).value.map(\.mode) == [.privacy, .media, .ambientOn, .privacy])
        let data = try Data(contentsOf: fixture.file)
        let archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(archive["samples"] as? [[String: Any]])
        let privacyRows = rows.filter { $0["mode"] as? String == "privacy" }
        #expect(privacyRows.count == 2)
        for row in privacyRows {
            #expect(Set(row.keys) == ["timestamp", "mode", "batteryLevel", "charging", "appLaunched"])
        }
    }
}
