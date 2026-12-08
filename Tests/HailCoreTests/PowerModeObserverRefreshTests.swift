import Foundation
import Synchronization
import Testing
@testable import HailCore

@MainActor
extension PowerStationModeSnapshotTests {
    @Test func observerReschedulesExpiryForAnIdenticalLiveMediaNotice() async throws {
        let archive = try PowerStoreFixture()
        defer { archive.remove() }
        let wall = Mutex(Self.wallMilliseconds)
        try await withConnection(wallNow: { wall.withLock { $0 } }, { connection in
            let recorder = PowerModeRecorder(archive: archive, clock: connection.clock)
            defer { recorder.sleeper.finish() }
            let originalDeadline = connection.clock.now() + .seconds(60)
            let originalWake = try await observeLiveMedia(connection, recorder: recorder)
            let media = try #require(connection.media)
            let count = recorder.modes.count

            // A backward wall-clock step makes the same wire expiration extend the monotonic deadline.
            recorder.advance(by: 10)
            recorder.wall.date.addTimeInterval(-5)
            wall.withLock { $0 += 5_000 }
            try await connection.socket.push(timedMediaNotice)
            try await waitUntil { @MainActor in recorder.modes.count > count }

            let refreshedDeadline = originalDeadline + .seconds(5)
            #expect(connection.media == media)
            #expect(Array(recorder.modes.dropFirst(count)) == [.media])
            try #require(originalWake.isCancelled, "An identical live notice must cancel the original wake")
            let refreshed = try #require(recorder.observer.mediaTimer.armed)
            #expect(refreshed.deadline.binding == connection.binding)
            try await waitUntil { @MainActor in recorder.sleeper.deadlines.count == 2 }
            try #require(recorder.sleeper.deadlines == [originalDeadline, refreshedDeadline])

            let beforeExpiry = recorder.modes
            recorder.advance(by: 50)
            await originalWake.value
            #expect(recorder.modes == beforeExpiry)
            recorder.advance(by: 4)
            #expect(recorder.sleeper.deadlines == [refreshedDeadline])
            #expect(recorder.modes == beforeExpiry)
            recorder.advance(by: 1)
            await refreshed.task.value
            #expect(recorder.modes == beforeExpiry + [.ambientOn])
            let samples = try await archive.store.load(now: recorder.wall.date).value
            #expect(samples.map(\.mode) == [.ambientOn, .media, .ambientOn])
            #expect(samples.last?.timestamp == PowerStoreFixture.date.addingTimeInterval(60))
        })
    }
}
