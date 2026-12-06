import Foundation
import HailProtocol
import Testing
@testable import HailCore

extension PowerStationModeSnapshotTests {
    @MainActor
    struct Connection {
        let store: HostConnectionStore
        let host: HostEndpoint.Identifier
        let socket: ScriptedSocket
        let clock: TestInstantClock

        var duck: DuckModeStatus? { store.duckMode[host] }
        var media: MediaModeStatus? { store.mediaMode[host] }
        var local: PrivacySwitchLocal? { store.privacyLocal[host] }

        func finishSnapshot(duckOn: Bool = false, media: ControlPayload = .mediaMode(on: false)) async throws {
            try await socket.push(.duckMode(on: duckOn))
            try await socket.push(media)
            try await waitUntil { @MainActor in store.snapshots[host]?.state == .ready }
        }

        func read(at now: Date = PowerStoreFixture.date, ambientOn: Bool = true)
            -> (mode: PowerMode, expiration: Date?) {
            // Use the same inputs as StationScreenListening for this host and the mirrored app mapper.
            StationPowerMode.read(at: now, ambientOn: ambientOn, ready: store.snapshots[host]?.state == .ready,
                                  privacy: (duck, local?.request), media: ambientOn ? media : nil)
        }
    }

    func withConnection(
        socket: ScriptedSocket = ScriptedSocket(), transport: (any WebSocketTransport)? = nil,
        _ check: (Connection) async throws -> Void
    ) async throws {
        let endpoint = try endpoint()
        let connector = ScriptedConnector()
        let clock = TestInstantClock()
        let wallMilliseconds = Self.wallMilliseconds
        await connector.enqueue(.socket(transport ?? socket), for: endpoint.url)
        let store = HostConnectionStore(connector: connector, negotiationScheduler: { _, _ in },
                                        monotonicNow: clock.now, wallNow: { wallMilliseconds })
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
            try await socket.push(stationSnapshotHello)
            try await check(Connection(store: store, host: endpoint.id, socket: socket, clock: clock))
        } catch {
            await store.disconnect(endpoint.id)
            throw error
        }
        await store.disconnect(endpoint.id)
        let frames = try await socket.sentFrames()
        #expect(!frames.contains { if case .control(.setPrivacy) = $0.payload { true } else { false } })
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
