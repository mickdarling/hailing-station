import Foundation
import HailProtocol
import Testing
@testable import HailCore

extension PowerStationModeSnapshotTests {
    @MainActor
    struct Connection {
        let store: HostConnectionStore
        let binding: AmbientAudioBinding
        let socket: ScriptedSocket
        let clock: TestInstantClock
        let connector: ScriptedConnector

        var host: HostEndpoint.Identifier { binding.hostID }
        var duck: DuckModeStatus? { store.duckMode[host] }
        var media: MediaModeStatus? { store.mediaMode[host] }
        var local: PrivacySwitchLocal? { store.privacyLocal[host] }

        func finishSnapshot(duckOn: Bool = false, media: ControlPayload = .mediaMode(on: false)) async throws {
            try await socket.push(.duckMode(on: duckOn))
            try await socket.push(media)
            try await waitUntil { @MainActor in store.snapshots[host]?.state == .ready }
        }

        func read(at now: Date = PowerStoreFixture.date, ambientOn: Bool = true) -> StationPowerMode.Reading {
            StationPowerMode.read(at: now, instant: clock.now(), in: store, host: host,
                                  listening: .init(ambientOn: ambientOn, binding: binding, recoveryPending: false))
        }

        func startListening(for binding: AmbientAudioBinding) async {
            let controller = AmbientListeningController(
                notificationCenter: NotificationCenter(), requestPermission: { true },
                makeStreamer: { AmbientAudioStreamer(capture: FakeAudioCapture(), send: $0) },
                releaseSession: {}, send: { _, _ in }
            )
            await store.ambientController?.turnOff()
            store.ambientController = controller
            await controller.turnOn(for: binding)
        }
    }

    func withConnection(
        socket: ScriptedSocket = ScriptedSocket(), transport: (any WebSocketTransport)? = nil,
        wallNow: HostConnection.WallNow? = nil,
        sleep: HostConnection.Sleep? = nil,
        _ check: (Connection) async throws -> Void
    ) async throws {
        let endpoint = try endpoint()
        let connector = ScriptedConnector()
        let clock = TestInstantClock()
        let wallMilliseconds = Self.wallMilliseconds
        await connector.enqueue(.socket(transport ?? socket), for: endpoint.url)
        let store = HostConnectionStore(connector: connector, negotiationScheduler: { _, _ in },
                                        monotonicNow: clock.now, wallNow: wallNow ?? { wallMilliseconds },
                                        sleep: sleep ?? { try await Task.sleep(for: $0) })
        await store.upsert(endpoint)
        await store.connect(endpoint.id)
        do {
            try await waitUntil { try await !socket.sentFrames().isEmpty }
            let hello = try #require(await socket.sentFrames().first?.payload)
            guard case .control(.hello(let info)) = hello else {
                Issue.record("Expected Station's hello before sending the host snapshot")
                await store.disconnect(endpoint.id)
                return
            }
            #expect(info.capabilities.contains(ModeSnapshot.capability))
            let generation = try #require(store.snapshots[endpoint.id]?.connectionGeneration)
            let binding = AmbientAudioBinding(hostID: endpoint.id, targetID: "synthetic",
                                              connectionGeneration: generation, selection: 0)
            try await socket.push(stationSnapshotHello)
            try await check(Connection(store: store, binding: binding, socket: socket, clock: clock,
                                       connector: connector))
        } catch {
            await close(store)
            throw error
        }
        await close(store)
        let frames = try await socket.sentFrames()
        #expect(!frames.contains { if case .control(.setPrivacy) = $0.payload { true } else { false } })
    }

    private func close(_ store: HostConnectionStore) async {
        await store.ambientController?.turnOff()
        for host in store.order { await store.disconnect(host) }
    }
}

/// Drives absolute deadlines and deliberately allows a cancelled sleep to return.
@MainActor
final class PowerMediaTimerSleeper {
    let clock: TestInstantClock
    private var pending: [(deadline: ContinuousClock.Instant, resume: CheckedContinuation<Void, Never>)] = []
    private var finished = false
    var beforeWake: (() -> Void)?

    var deadlines: [ContinuousClock.Instant] { pending.map(\.deadline) }

    init(clock: TestInstantClock) { self.clock = clock }

    func sleep(until deadline: ContinuousClock.Instant) async {
        guard !finished, clock.now() < deadline else { return }
        await withCheckedContinuation { pending.append((deadline, $0)) }
        beforeWake?()
    }

    func advance(by duration: Duration) {
        clock.advance(by: duration)
        let now = clock.now()
        let due = pending.filter { $0.deadline <= now }
        pending.removeAll { $0.deadline <= now }
        due.forEach { $0.resume.resume() }
    }

    func finish() {
        finished = true
        let remaining = pending
        pending.removeAll()
        remaining.forEach { $0.resume.resume() }
    }
}

/// Keep the explicit local tap unresolved in the store without delivering its write to the scripted host.
actor PendingPrivacyWrite: WebSocketTransport {
    let socket: ScriptedSocket
    let release = AsyncStream<Void>.makeStream()
    private(set) var waitingToWrite = false

    init(socket: ScriptedSocket) { self.socket = socket }

    func send(_ data: Data) async throws {
        if !waitingToWrite, case .control(.setPrivacy(on: true)) = try FrameCoding.decode(data).payload {
            waitingToWrite = true
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
            throw CancellationError()
        }
        await socket.send(data)
    }

    func receive() async throws -> Data { try await socket.receive() }
    func close() async { await socket.close() }
}

extension PowerStationModeSnapshotTests {
    @Test(arguments: [false, true])
    func hostOrGenerationChangeCancelsArmedMediaTimerAtTheSameDeadline(changeHost: Bool) async throws {
        let sleeper = PowerMediaTimerSleeper(clock: TestInstantClock())
        defer { sleeper.finish() }
        let timer = PowerMediaExpiry(sleep: sleeper.sleep)
        let start = sleeper.clock.now()
        let deadline = start + .seconds(60)
        let old = AmbientAudioBinding(hostID: "first-host", targetID: "synthetic",
                                      connectionGeneration: UUID(), selection: 0)
        let current = AmbientAudioBinding(hostID: changeHost ? "second-host" : old.hostID, targetID: old.targetID,
                                          connectionGeneration: changeHost ? old.connectionGeneration : UUID(),
                                          selection: old.selection)
        timer.update([.init(binding: old, instant: deadline)], at: start) { _ in
            Issue.record("The retired timer re-fired the sampler")
        }
        let retired = try #require(timer.armed?.task)
        try await waitUntil { @MainActor in !sleeper.deadlines.isEmpty }
        var wakeups: [AmbientAudioBinding] = []
        timer.update([.init(binding: current, instant: deadline)], at: start) { wakeups.append($0.binding) }
        #expect(retired.isCancelled)
        let active = try #require(timer.armed?.task)
        try #require(timer.armed?.deadline.binding == current)
        try await waitUntil { @MainActor in sleeper.deadlines.count == 2 }
        try #require(sleeper.deadlines == [deadline, deadline])
        sleeper.advance(by: .seconds(60))
        await retired.value
        await active.value
        #expect(wakeups == [current])
    }

    @Test func sameIDEndpointReplacementRetiresOnlyTheTelemetryDeadline() async throws {
        try await withConnection { connection in
            try await connection.finishSnapshot()
            let expires = Self.wallMilliseconds + 60_000
            try await connection.socket.push(.mediaMode(on: true, reason: "voice", expires: expires))
            try await waitUntil { @MainActor in connection.store.mediaDeadline(for: connection.host) != nil }
            let oldMode = try #require(connection.media)
            let replacement = try endpoint(connection.host, "ws://127.0.0.1:18765")
            await connection.store.upsert(replacement)
            #expect(connection.store.snapshots[connection.host]?.connectionGeneration
                    != connection.binding.connectionGeneration)
            #expect(connection.store.mediaDeadline(for: connection.host) == nil)
            #expect(connection.media == oldMode)
            #expect(connection.read().mode == .privacy)
            #expect(connection.read().mediaExpiry == nil)
        }
    }
}
