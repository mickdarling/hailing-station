import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite struct StationModeSnapshotFieldTests {
    @Test(arguments: ExtraField.allCases)
    func invalidSnapshotFieldsFailNegotiationBeforePublishing(_ extra: ExtraField) async throws {
        let rig = try await connect()
        try await rig.socket.push(extra.frame(for: .duckMode(on: true), position: .duck))
        try await rig.socket.push(extra.frame(for: .mediaMode(on: true), position: .media))

        let failure = HostConnectionFailure.malformed("invalid mode snapshot frame")
        try await waitUntil { await rig.snapshots.states().contains(.failed(reason: failure.description)) }
        #expect(await !rig.snapshots.states().contains(.ready))
        #expect(await rig.notices.payloads.isEmpty)
        await rig.connection.disconnect()
    }

    @Test(arguments: [nil, 1_800_000_000_000] as [Int64?])
    func validSnapshotAndLiveDuckFieldsArePublished(expiry: Int64?) async throws {
        let rig = try await connect()
        let duck = ControlPayload.duckMode(on: true)
        let media = ControlPayload.mediaMode(on: true, expires: expiry)
        try await rig.socket.push(duck)
        try await rig.socket.push(media)

        try await waitUntil { await rig.connection.currentSnapshot().state == .ready }
        #expect(await rig.notices.payloads == [.control(duck), .control(media)])
        let live = ControlPayload.duckMode(on: true, reason: "voice", expires: 1_800_000_000_000)
        try await rig.socket.push(live)
        try await waitUntil { await rig.notices.payloads.count == 3 }
        #expect(await rig.notices.payloads == [.control(duck), .control(media), .control(live)])
        await rig.connection.disconnect()
    }

    enum Position { case duck, media }

    enum ExtraField: CaseIterable {
        case duckExpiry, duckReason, mediaReason, nullDuckExpiry, nullDuckReason, nullMediaReason
        case nullMediaExpiry, zeroMediaExpiry, negativeMediaExpiry, fractionalMediaExpiry

        func frame(for control: ControlPayload, position: Position) throws -> Data {
            let frame = Frame(timestamp: 1, source: "haild", payload: .control(control))
            let data = try FrameCoding.encode(frame)
            let field: (String, Any)
            switch (self, position) {
            case (.duckExpiry, .duck): field = ("expires", 1_800_000_000_000 as Int64)
            case (.duckReason, .duck), (.mediaReason, .media): field = ("reason", "voice")
            case (.nullDuckExpiry, .duck), (.nullMediaExpiry, .media): field = ("expires", NSNull())
            case (.nullDuckReason, .duck), (.nullMediaReason, .media): field = ("reason", NSNull())
            case (.zeroMediaExpiry, .media): field = ("expires", 0)
            case (.negativeMediaExpiry, .media): field = ("expires", -1)
            case (.fractionalMediaExpiry, .media): field = ("expires", 1.5)
            default: return data
            }
            var envelope = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            var payload = try #require(envelope["payload"] as? [String: Any])
            payload[field.0] = field.1
            envelope["payload"] = payload
            return try JSONSerialization.data(withJSONObject: envelope)
        }
    }

    private struct Rig {
        let connection: HostConnection
        let socket: ScriptedSocket
        let snapshots: SnapshotRecorder
        let notices: ModeNoticeRecorder
    }

    private func connect() async throws -> Rig {
        let endpoint = try endpoint()
        let socket = ScriptedSocket()
        let connector = ScriptedConnector()
        let snapshots = SnapshotRecorder()
        let notices = ModeNoticeRecorder()
        await connector.enqueue(.socket(socket), for: endpoint.url)
        let connection = HostConnection(
            endpoint: endpoint, connector: connector, negotiationScheduler: { _, _ in },
            observer: { await snapshots.append($0) }, replyObserver: { await notices.append($0.frame.payload) }
        )
        await connection.connect()
        try await socket.push(stationSnapshotHello)
        return Rig(connection: connection, socket: socket, snapshots: snapshots, notices: notices)
    }
}

private actor ModeNoticeRecorder {
    private(set) var payloads: [FramePayload] = []
    func append(_ payload: FramePayload) { payloads.append(payload) }
}
