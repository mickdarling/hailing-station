import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite struct StationModeSnapshotFailureTests {
    @Test(arguments: InvalidSnapshot.allCases)
    func invalidSnapshotFailsBeforeReadyOrPublishingNotices(_ invalid: InvalidSnapshot) async throws {
        let endpoint = try endpoint()
        let socket = ScriptedSocket()
        let connector = ScriptedConnector()
        let snapshots = SnapshotRecorder()
        let notices = NoticeRecorder()
        await connector.enqueue(.socket(socket), for: endpoint.url)
        let connection = HostConnection(
            endpoint: endpoint, connector: connector, negotiationScheduler: { _, _ in },
            observer: { await snapshots.append($0) }, replyObserver: { await notices.append($0) }
        )
        await connection.connect()
        try await socket.push(stationSnapshotHello)
        try await invalid.push(to: socket)

        let failed = HostConnectionState.failed(reason: HostConnectionFailure.malformed(invalid.reason).description)
        try await waitUntil { await snapshots.states().contains(failed) }
        #expect(await !snapshots.states().contains(.ready))
        #expect(await notices.events.isEmpty)
        await connection.disconnect()
    }

    @Test func deadlineSupersedesSnapshotReadAndLateFramePublishesNothing() async throws {
        let endpoint = try endpoint()
        let stale = StalledSnapshotSocket()
        let replacement = ScriptedSocket()
        let connector = ScriptedConnector()
        let deadline = DeadlineGate()
        let snapshots = SnapshotRecorder()
        let notices = NoticeRecorder()
        await connector.enqueue(.socket(stale), for: endpoint.url)
        await connector.enqueue(.socket(replacement), for: endpoint.url)
        let connection = HostConnection(
            endpoint: endpoint, connector: connector,
            negotiationScheduler: { deadline.schedule($0, action: $1) }, sleep: { _ in },
            observer: { await snapshots.append($0) }, replyObserver: { await notices.append($0) }
        )
        await connection.connect()
        try await stale.base.push(stationSnapshotHello)
        try await stale.base.push(.duckMode(on: true))
        try await waitUntil { await stale.receiveCount == 3 }
        let staleLoop = try #require(await connection.loopTask)
        let stalled = await connection.currentSnapshot()
        #expect(stalled.state == .negotiating)
        #expect(await notices.events.isEmpty)

        deadline.fire()
        try await replacement.push(hostHello())
        try await waitUntil { await connection.currentSnapshot().state == .ready }
        #expect(await stale.base.closeCount == 1)
        #expect(await connection.currentSnapshot().connectionGeneration != stalled.connectionGeneration)
        try await stale.base.push(.mediaMode(on: false))
        await staleLoop.value
        #expect(await notices.events.isEmpty)
        #expect(await snapshots.values.filter { $0.state == .ready }.count == 1)
        await connection.disconnect()
    }
}

extension StationModeSnapshotFailureTests {
    enum InvalidSnapshot: CaseIterable {
        case wrongOrder, wrongSecondMode, malformedMedia, wrongVersion

        var reason: String {
            switch self {
            case .wrongOrder: "expected duck mode snapshot"
            case .wrongSecondMode: "expected media mode snapshot"
            case .malformedMedia, .wrongVersion: "invalid mode snapshot frame"
            }
        }

        func push(to socket: ScriptedSocket) async throws {
            switch self {
            case .wrongOrder:
                try await socket.push(.mediaMode(on: false))
            case .wrongSecondMode:
                try await socket.push(.duckMode(on: false))
                try await socket.push(.duckMode(on: true))
            case .malformedMedia:
                try await socket.push(.duckMode(on: false))
                try await socket.push(Data("malformed".utf8))
            case .wrongVersion:
                try await socket.push(.duckMode(on: false), version: ProtocolVersion.current + 1)
            }
        }
    }
}

private actor NoticeRecorder {
    private(set) var events: [HostReplyEvent] = []
    func append(_ event: HostReplyEvent) { events.append(event) }
}

private actor StalledSnapshotSocket: WebSocketTransport {
    let base = ScriptedSocket(finishReceiveOnClose: false)
    private(set) var receiveCount = 0

    func send(_ data: Data) async { await base.send(data) }
    func close() async { await base.close() }
    func receive() async throws -> Data {
        receiveCount += 1
        return try await base.receive()
    }
}
