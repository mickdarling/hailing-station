import Foundation
import Testing
@testable import HailCore

@MainActor
extension PowerStationModeSnapshotTests {
    enum BindingRetirement: CaseIterable {
        case hostChange, sameIDReplacement, generationChange, disconnect, removal
    }

    @Test(arguments: BindingRetirement.allCases)
    func observerCancelsRetiredMediaBinding(_ retirement: BindingRetirement) async throws {
        let archive = try PowerStoreFixture()
        defer { archive.remove() }
        try await withConnection(sleep: { _ in
            // Only the generation-change case expects a retry, with its next socket already queued.
            guard retirement == .generationChange else { throw CancellationError() }
            try Task.checkCancellation()
        }, { connection in
            let recorder = PowerModeRecorder(archive: archive, clock: connection.clock)
            defer { recorder.sleeper.finish() }
            let retired = try await observeLiveMedia(connection, recorder: recorder)
            let mode = try await retireBinding(connection, by: retirement)
            try await waitUntil { @MainActor in retired.isCancelled && recorder.modes.last == mode }
            #expect(recorder.observer.mediaTimer.armed == nil)
            let recorded = try await archive.store.load(now: recorder.wall.date).value
            recorder.advance(by: 60)
            await retired.value
            let samples = try await archive.store.load(now: recorder.wall.date).value
            #expect(samples == recorded)
            #expect(samples.first?.mode == .ambientOn)
            #expect(samples.contains { $0.mode == .media })
            #expect(samples.last?.mode == mode)
        })
    }

    @Test func observerRechecksBindingWhenWakePrecedesStoreObservation() async throws {
        let archive = try PowerStoreFixture()
        defer { archive.remove() }
        try await withConnection { connection in
            let recorder = PowerModeRecorder(archive: archive, clock: connection.clock)
            defer { recorder.sleeper.finish() }
            let wake = try await observeLiveMedia(connection, recorder: recorder)
            // Change the binding as sleep returns, before the queued observation can cancel the timer.
            let original = try #require(connection.store.ambientController)
            defer { connection.store.ambientController = original }
            recorder.sleeper.beforeWake = { connection.store.ambientController = nil }
            let count = recorder.modes.count
            recorder.advance(by: 60)
            await wake.value
            try await waitUntil { @MainActor in recorder.modes.last == .ambientOff }
            #expect(!wake.isCancelled)
            #expect(Array(recorder.modes.dropFirst(count)) == [.ambientOff])
            let samples = try await archive.store.load(now: recorder.wall.date).value
            #expect(samples.map(\.mode) == [.ambientOn, .media, .ambientOff])
        }
    }

    @Test func observerKeepsPrivacyWhenLiveMediaExpires() async throws {
        let archive = try PowerStoreFixture()
        defer { archive.remove() }
        try await withConnection { connection in
            let recorder = PowerModeRecorder(archive: archive, clock: connection.clock)
            defer { recorder.sleeper.finish() }
            let wake = try await observeLiveMedia(connection, recorder: recorder)
            try await connection.socket.push(.duckMode(on: true))
            try await waitUntil { @MainActor in recorder.modes.last == .privacy }
            let count = recorder.modes.count
            recorder.advance(by: 60)
            await wake.value
            #expect(Array(recorder.modes.dropFirst(count)) == [.privacy])
            #expect(connection.media?.on == true)
            let samples = try await archive.store.load(now: recorder.wall.date).value
            #expect(samples.map(\.mode) == [.ambientOn, .media, .privacy])
        }
    }

    private func observeLiveMedia(
        _ connection: Connection, recorder: PowerModeRecorder
    ) async throws -> Task<Void, Never> {
        try await connection.finishSnapshot()
        await connection.startListening(for: connection.binding)
        recorder.observe(connection)
        #expect(recorder.modes == [.ambientOn])
        try await connection.socket.push(timedMediaNotice)
        try await waitUntil { @MainActor in recorder.modes.last == .media }
        let armed = try #require(recorder.observer.mediaTimer.armed)
        #expect(armed.deadline.binding == connection.binding)
        try await waitUntil { @MainActor in !recorder.sleeper.deadlines.isEmpty }
        #expect(recorder.sleeper.deadlines == [connection.clock.now() + .seconds(60)])
        return armed.task
    }

    private func retireBinding(_ connection: Connection, by retirement: BindingRetirement) async throws -> PowerMode {
        switch retirement {
        case .hostChange:
            let other = try endpoint("mac-2", "ws://127.0.0.1:18765")
            let socket = ScriptedSocket()
            await connection.store.upsert(other)
            await connection.connector.enqueue(.socket(socket), for: other.url)
            await connection.store.connect(other.id)
            let binding = try await finishPublicSnapshot(on: socket, host: other.id, in: connection.store)
            await connection.startListening(for: binding)
            #expect(connection.store.mediaDeadline(for: connection.host) != nil)
            return .ambientOn
        case .sameIDReplacement:
            let replacement = try endpoint(connection.host, "ws://127.0.0.1:18765")
            await connection.store.upsert(replacement)
            #expect(connection.store.mediaDeadline(for: connection.host) == nil)
        case .generationChange:
            let snapshot = try #require(connection.store.snapshots[connection.host])
            let socket = ScriptedSocket()
            await connection.connector.enqueue(.socket(socket), for: snapshot.endpoint.url)
            await connection.socket.fail()
            let binding = try await finishPublicSnapshot(on: socket, host: connection.host, in: connection.store)
            #expect(binding.connectionGeneration != connection.binding.connectionGeneration)
            #expect(connection.store.mediaDeadline(for: connection.host) == nil)
            return connection.store.ambientController?.isOn == true ? .privacy : .ambientOff
        case .disconnect:
            await connection.store.disconnect(connection.host)
        case .removal:
            await connection.store.remove(connection.host)
        }
        return .privacy
    }

    private func finishPublicSnapshot(
        on socket: ScriptedSocket, host: HostEndpoint.Identifier, in store: HostConnectionStore
    ) async throws -> AmbientAudioBinding {
        try await waitUntil { try await !socket.sentFrames().isEmpty }
        try await socket.push(stationSnapshotHello)
        try await socket.push(.duckMode(on: false))
        try await socket.push(.mediaMode(on: false))
        try await waitUntil { @MainActor in store.snapshots[host]?.state == .ready }
        let generation = try #require(store.snapshots[host]?.connectionGeneration)
        return AmbientAudioBinding(hostID: host, targetID: "synthetic", connectionGeneration: generation, selection: 0)
    }
}

@MainActor
final class PowerModeRecorder {
    let wall = PowerSamplerTests.FakeClock()
    let sleeper: PowerMediaTimerSleeper
    private let events: PowerSamplingEvents
    private(set) var modes: [PowerMode] = []

    lazy var observer = PowerModeObserver(
        now: { [wall] in wall.date }, instant: sleeper.clock.now, sleep: sleeper.sleep,
        record: { [weak self] reading in
            self?.modes.append(reading.mode)
            self?.events.observeMode(reading.mode, expiration: reading.privacyExpiration)
        }
    )

    init(archive: PowerStoreFixture, clock: TestInstantClock) {
        sleeper = PowerMediaTimerSleeper(clock: clock)
        let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: archive.store,
                                   now: { [wall] in wall.date }, instant: clock.now)
        events = PowerSamplingEvents(sampler: sampler)
    }

    func observe(_ connection: PowerStationModeSnapshotTests.Connection) {
        let host = connection.host
        observer.attach(connection.store) { host }
        observer.observeModes()
    }

    func advance(by seconds: Int) {
        wall.date.addTimeInterval(TimeInterval(seconds))
        sleeper.advance(by: .seconds(seconds))
    }
}
