import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
struct PowerStationModeSnapshotTests {
    static let wallMilliseconds: Int64 = 1_800_000_000_000

    @Test func publicSnapshotUsesTheLocalAmbientState() async throws {
        try await withConnection { connection in
            try await connection.finishSnapshot()
            #expect(connection.duck == DuckModeStatus(on: false))
            #expect(connection.media == MediaModeStatus(on: false))
            #expect(connection.local == nil)
            #expect(connection.read(ambientOn: true).mode == .ambientOn)
            #expect(connection.read(ambientOn: false).mode == .ambientOff)
        }
    }

    @Test func mediaSnapshotSchedulesItsExpiry() async throws {
        try await withConnection { connection in
            let expiry = PowerStoreFixture.date.addingTimeInterval(60)
            try await connection.finishSnapshot(media: .mediaMode(on: true, expires: Self.wallMilliseconds + 60_000))
            #expect(connection.duck == DuckModeStatus(on: false))
            #expect(connection.media == MediaModeStatus(on: true, expires: expiry))
            #expect(connection.local == nil)
            let reading = connection.read()
            #expect(reading.mode == .media)
            #expect(reading.mediaExpiry?.instant == connection.clock.now() + .seconds(60))

            connection.clock.advance(by: .seconds(60))
            #expect(connection.media == MediaModeStatus(on: false))
            #expect(connection.read(at: expiry).mode == .ambientOn)
            let timer = PowerMediaExpiry()
            timer.update(connection.read(at: expiry).mediaExpiry.map { [$0] } ?? [], at: connection.clock.now()) { _ in
                Issue.record("An already expired snapshot rearmed the timer")
            }
            #expect(timer.armed == nil)
        }
    }

    @Test func privateSnapshotIsPrivateWithoutALocalRequest() async throws {
        try await withConnection { connection in
            try await connection.finishSnapshot(duckOn: true)
            #expect(connection.duck == DuckModeStatus(on: true))
            #expect(connection.media == MediaModeStatus(on: false))
            #expect(connection.local == nil)
            #expect(connection.read().mode == .privacy)
        }
    }

    @Test func heldElsewhereBeforeAnyLiveDuckNoticeIsPrivate() async throws {
        try await withConnection { connection in
            try await connection.finishSnapshot()
            #expect(connection.read().mode == .ambientOn)
            try await connection.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
            try await waitUntil { @MainActor in connection.duck?.reason == "held_elsewhere" }
            #expect(connection.duck == DuckModeStatus(on: true, reason: "held_elsewhere"))
            #expect(connection.media == MediaModeStatus(on: false))
            #expect(connection.local == nil)
            #expect(connection.store.privacySwitch(connection.host).shown == .unconfirmed)
            #expect(connection.read().mode == .privacy)
        }
    }

    @Test func reasonOnTheSnapshotItselfLeavesModeUnknownAndPrivate() async throws {
        try await withConnection { connection in
            try await connection.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
            try await connection.socket.push(.mediaMode(on: false))
            let failure = HostConnectionFailure.malformed("invalid mode snapshot frame")
            try await waitUntil { @MainActor in
                connection.store.snapshots[connection.host]?.state == .failed(reason: failure.description)
            }
            #expect(connection.duck == nil && connection.media == nil && connection.local == nil)
            #expect(connection.read().mode == .privacy)
        }
    }

    @Test func connectedWithoutSnapshotNoticesIsPrivate() async throws {
        try await withConnection { connection in
            #expect(connection.store.snapshots[connection.host]?.state == .negotiating)
            #expect(connection.duck == nil && connection.media == nil && connection.local == nil)
            #expect(connection.read().mode == .privacy)
        }
    }

    @Test func localPrivacyOnStaysPrivatePastTheDisplayTimeout() async throws {
        let socket = ScriptedSocket()
        let transport = PendingPrivacyWrite(socket: socket)
        try await withConnection(socket: socket, transport: transport) { connection in
            try await connection.finishSnapshot()
            #expect(connection.read().mode == .ambientOn)

            let tap = Task { try await connection.store.setPrivacy(on: true, host: connection.host) }
            defer { transport.release.continuation.finish() }
            try await waitUntil { await transport.waitingToWrite }
            let request = try #require(connection.local?.request)
            #expect(request.on)
            #expect(connection.duck == DuckModeStatus(on: false))
            #expect(connection.read(at: request.at).mode == .privacy)

            let late = request.at.addingTimeInterval(PrivacySwitchStatus.pendingTimeout + 1)
            let display = connection.store.privacySwitch(connection.host, now: late)
            #expect(!display.pending && display.shown == .confirmedNotPrivate)
            #expect(connection.local?.request == request)
            #expect(connection.read(at: late).mode == .privacy)

            transport.release.continuation.finish()
            await #expect(throws: CancellationError.self) { try await tap.value }
        }
    }

    @Test func livePrivacyOnAfterPublicSnapshotWritesOnlyPrivacyKeys() async throws {
        let archive = try PowerStoreFixture()
        defer { archive.remove() }
        let clock = PowerSamplerTests.FakeClock()
        let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: archive.store,
                                   now: { clock.date }, instant: { clock.instant })
        let events = PowerSamplingEvents(sampler: sampler)

        try await withConnection { connection in
            try await connection.finishSnapshot()
            let initial = connection.read(at: clock.date)
            let launch = try #require(events.observeMode(initial.mode, expiration: initial.privacyExpiration).sample)
            try await launch.value

            clock.advance(1)
            let expiry = clock.date.addingTimeInterval(60)
            let expiryMilliseconds = Self.wallMilliseconds + 61_000
            try await connection.socket.push(.duckMode(on: true, reason: "voice", expires: expiryMilliseconds))
            let live = DuckModeStatus(on: true, reason: "voice", expires: expiry)
            try await waitUntil { @MainActor in connection.duck == live }
            #expect(connection.local == nil)
            let reading = connection.read(at: clock.date)
            #expect(reading.mode == .privacy)
            #expect(connection.read(at: expiry).mode == .privacy)
            let change = try #require(events.observeMode(reading.mode, expiration: reading.privacyExpiration).sample)
            try await change.value

            #expect(try await archive.store.load(now: clock.date).value.map(\.mode) == [.ambientOn, .privacy])
            let data = try Data(contentsOf: archive.file)
            let file = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rows = try #require(file["samples"] as? [[String: Any]])
            let sample = try #require(rows.last)
            #expect(sample["mode"] as? String == "privacy")
            #expect(Set(sample.keys) == ["timestamp", "mode", "batteryLevel", "charging", "appLaunched"])
        }
    }
}
