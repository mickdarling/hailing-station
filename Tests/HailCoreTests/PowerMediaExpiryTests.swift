import Foundation
import HailProtocol
import Observation
import Synchronization
import Testing
@testable import HailCore

@MainActor
extension PowerStationModeSnapshotTests {
    @Test(arguments: [false, true], [-3_600.0, 3_600.0])
    func observerRecordsMediaExpiryAfterAWallClockStep(fromSnapshot: Bool, step: TimeInterval) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        try await withConnection { connection in
            let start = connection.clock.now()
            let deadline = start + .seconds(60)
            try await startTimedMedia(connection, fromSnapshot: fromSnapshot, duckOn: true)
            #expect(connection.store.mediaDeadline(for: connection.host) == deadline)

            // Step the wall clock between receipt and the first telemetry read.
            let recorder = PowerModeRecorder(archive: fixture, clock: connection.clock)
            defer { recorder.sleeper.finish() }
            recorder.wall.date.addTimeInterval(step)
            await connection.startListening(for: connection.binding)
            recorder.observe(connection)
            #expect(recorder.modes == [.privacy])
            let wake = try #require(recorder.observer.mediaTimer.armed?.task)
            try await waitUntil { @MainActor in !recorder.sleeper.deadlines.isEmpty }
            try #require(recorder.sleeper.deadlines == [deadline])

            try await setDuckMode(on: false, for: connection)
            try await waitUntil { @MainActor in recorder.modes.last == .media }
            await expectTimerWake(wake, deadline: deadline, recorder: recorder)

            #expect(connection.media == (fromSnapshot ? MediaModeStatus(on: false) : timedMediaStatus))
            try await setDuckMode(on: true, for: connection)
            try await waitUntil { @MainActor in recorder.modes.last == .privacy }
            try await expectMediaTransition(in: fixture, at: recorder.wall.date)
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
            #expect(connection.read().mediaExpiry != nil)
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
        }
    }

    private func expectTimerWake(
        _ wake: Task<Void, Never>, deadline: ContinuousClock.Instant, recorder: PowerModeRecorder
    ) async {
        let count = recorder.modes.count
        recorder.advance(by: 59)
        #expect(recorder.sleeper.deadlines == [deadline])
        #expect(recorder.modes.count == count)
        recorder.advance(by: 1)
        await wake.value
        #expect(Array(recorder.modes.dropFirst(count)) == [.ambientOn])
        #expect(recorder.observer.mediaTimer.armed == nil)
    }

    var timedMediaNotice: ControlPayload {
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
