import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite struct StationModeSnapshotLifetimeTests {
    private static let wallTime: Int64 = 1_800_000_000_000

    @Test func deadlineRejectsSnapshotQueuedForStoreDelivery() async throws {
        let endpoint = try endpoint()
        let store = try await negotiatingStore(endpoint)
        let generation = try #require(store.snapshots[endpoint.id]?.connectionGeneration)

        let stale = ScriptedSocket()
        let replacement = ScriptedSocket()
        let connector = ScriptedConnector()
        let deadline = DeadlineGate()
        let delivery = SleepGate()
        await connector.enqueue(.socket(stale), for: endpoint.url)
        await connector.enqueue(.socket(replacement), for: endpoint.url)
        let connection = HostConnection(
            endpoint: endpoint, connector: connector,
            negotiationScheduler: { deadline.schedule($0, action: $1) }, sleep: { _ in },
            replyObserver: { event in
                if event.frame.payload == .control(.duckMode(on: true)) { try? await delivery.sleep(.zero) }
                // Hold the store's published negotiating UUID constant to model a queued main-actor delivery.
                _ = await HostNoticeOrigin.$generation.withValue(generation) { await store.receiveAmbientNotice(event) }
            }
        )
        await connection.connect()
        try await stale.push(stationSnapshotHello)
        try await stale.push(.duckMode(on: true))
        try await stale.push(.mediaMode(on: true))
        try await waitUntil { await delivery.isWaiting() }
        let staleLoop = try #require(await connection.loopTask)
        let staleGeneration = await connection.currentSnapshot().connectionGeneration

        deadline.fire()
        try await waitUntil { await stale.closeCount == 1 }
        await delivery.fire()
        await staleLoop.value
        #expect(store.snapshots[endpoint.id]?.connectionGeneration == generation)
        #expect(store.duckMode[endpoint.id] == nil && store.mediaMode[endpoint.id] == nil)

        try await replacement.push(stationSnapshotHello)
        try await replacement.push(.duckMode(on: false))
        try await replacement.push(.mediaMode(on: true))
        try await waitUntil { await connection.currentSnapshot().state == .ready }
        #expect(await connection.currentSnapshot().connectionGeneration != staleGeneration)
        #expect(store.duckMode[endpoint.id] == DuckModeStatus(on: false))
        #expect(store.mediaMode[endpoint.id] == MediaModeStatus(on: true))
        await connection.disconnect()
        await store.disconnect(endpoint.id)
    }

    private func negotiatingStore(_ endpoint: HostEndpoint) async throws -> HostConnectionStore {
        let connector = ScriptedConnector()
        await connector.enqueue(.socket(ScriptedSocket()), for: endpoint.url)
        let store = HostConnectionStore(connector: connector, negotiationScheduler: { _, _ in })
        await store.upsert(endpoint)
        await store.connect(endpoint.id)
        try await waitUntil { @MainActor in store.snapshots[endpoint.id]?.state == .negotiating }
        return store
    }

    @Test(arguments: [false, true])
    func streamStartWaitsForLivePrivacyAfterSnapshotOn(snapshotOn: Bool) async throws {
        let ready = try await readyStore(snapshotOn: snapshotOn, media: .mediaMode(on: false))
        let (store, host, socket) = (ready.store, ready.endpoint.id, ready.socket)
        let target = CardsArrivalRig.target.id
        try await HostConnectionStoreAmbientBindingTests().select(target, on: ready)
        let binding = try #require(store.ambientBinding(host: host, targetID: target))
        try await store.sendAudio(ambientSegment(), to: binding)
        store.ambientStreaming = true

        #expect(store.privacySwitch(host).shown == (snapshotOn ? .unconfirmed : .confirmedNotPrivate))
        #expect(store.duckMode[host]?.isOn() == snapshotOn)
        #expect(permitsNewSpeech(store, host: host, generation: binding.connectionGeneration) == !snapshotOn)
        try await socket.push(.duckMode(on: true))
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedPrivate }
        try await socket.push(.duckMode(on: false))
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedNotPrivate }
        #expect(permitsNewSpeech(store, host: host, generation: binding.connectionGeneration))
        #expect(try await socket.sentFrames().filter {
            if case .control(.setPrivacy) = $0.payload { true } else { false }
        }.isEmpty)
        await store.disconnect(host)
    }

    @Test(arguments: [false, true])
    func mediaSnapshotExpiryOnlyClearsTheSnapshot(liveOn: Bool) async throws {
        let clock = TestInstantClock()
        let media = ControlPayload.mediaMode(on: true, expires: Self.wallTime + 2_000)
        let ready = try await readyStore(snapshotOn: false, media: media, clock: clock)
        let (store, host, socket) = (ready.store, ready.endpoint.id, ready.socket)
        let generation = try #require(store.snapshots[host]?.connectionGeneration)
        store.ambientStreaming = true

        #expect(store.mediaMode[host]?.on == true)
        #expect(!permitsNewSpeech(store, host: host, generation: generation))
        if liveOn {
            try await socket.push(.mediaMode(on: true, reason: "voice"))
            try await waitUntil { @MainActor in store.mediaMode[host]?.reason == "voice" }
        }
        clock.advance(by: .seconds(3))
        #expect(store.mediaMode[host] == MediaModeStatus(on: liveOn, reason: liveOn ? "voice" : nil))
        #expect(permitsNewSpeech(store, host: host, generation: generation) == !liveOn)
        await store.disconnect(host)
    }

    private func readyStore(snapshotOn: Bool, media: ControlPayload, clock: TestInstantClock = TestInstantClock())
        async throws -> HostConnectionStoreAmbientBindingTests.ReadyStore {
        let endpoint = try endpoint()
        let socket = ScriptedSocket()
        let connector = ScriptedConnector()
        await connector.enqueue(.socket(socket), for: endpoint.url)
        let wallTime = Self.wallTime
        let store = HostConnectionStore(
            connector: connector, deadlineSleep: { _ in throw CancellationError() }, negotiationScheduler: { _, _ in },
            monotonicNow: clock.now, wallNow: { wallTime }
        )
        await store.upsert(endpoint)
        try await socket.push(.hello(HelloInfo(versions: VersionNegotiation.supported, capabilities: [
            ModeSnapshot.capability, DuckMode.privacySwitchCapability, SessionUpdateCard.capability,
            SessionUpdateCard.audioCapability, HostConnection.streamAudioCapability, "ping", "select_target"
        ], deviceName: "Synthetic")))
        try await socket.push(.duckMode(on: snapshotOn))
        try await socket.push(media)
        try await socket.push(.targets([CardsArrivalRig.target]))
        await store.connect(endpoint.id)
        try await waitUntil { @MainActor in store.snapshots[endpoint.id]?.receivedTargetList == true }
        return .init(store: store, endpoint: endpoint, socket: socket)
    }

    private func permitsNewSpeech(_ store: HostConnectionStore, host: HostEndpoint.Identifier, generation: UUID)
        -> Bool {
        let update = UUID()
        let target = CardsArrivalRig.target.id
        let descriptor = ReplyDescriptor(id: update, hostID: "host", targetID: target, audioStreamID: UUID(),
                                         priority: .background, sessionUpdateID: update)
        let event = HostReplyEvent(endpointID: host, frame: Frame(timestamp: 1, target: target, source: "host",
            payload: .control(.sessionUpdate(update: update, session: "Synthetic", priority: "action",
                                             text: "Synthetic decision.", card: "Choose an option."))))
        HostNoticeOrigin.$generation.withValue(generation) { store.recordSessionUpdateSpeech(event, allowed: true) }
        return store.permitsProactiveSpeech(host, generation: generation, descriptor: descriptor)
    }
}
