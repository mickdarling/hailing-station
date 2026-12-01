#if os(macOS)
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget)
struct AmbientAttributionTests {
    @Test func startAndEndCarryTheSameDeviceAndProducerSession() async throws {
        let rig = try await RestoreRig(phrase: nil)
        defer { rig.close() }
        let install = UUID()
        let peer = try await SnapshotPeer(rig, deviceID: install, kind: "pad")
        defer { peer.close() }
        try await recipientSocketSend(RestoreRig.segment(UUID(), 0, fill: 0), on: peer.socket)
        try #require(await eventually { rig.router.activePipeline?.childStarted == true })
        let pipeline = try #require(rig.router.activePipeline)
        // Close first so the end has to use the run's captured attribution after device claims go away.
        peer.close()
        try #require(await eventually { rig.details("ambient_ended").count == 1 })
        await rig.finish()

        let pair = rig.events.list.withLock { $0.filter { ["ambient_started", "ambient_ended"].contains($0.event) } }
        #expect(pair.map(\.event) == ["ambient_started", "ambient_ended"])
        for record in pair {
            let encoded = try JSONEncoder().encode(record)
            let logged = try JSONDecoder().decode(WebSocketListenerEvent.self, from: encoded)
            #expect(logged.sessionID == peer.connection && logged.endpoint == nil)
            #expect(logged.ambientAttribution?.deviceKind == "pad")
            #expect(logged.ambientAttribution?.deviceID == install)
            #expect(logged.ambientAttribution?.producerSessionID == pipeline.session)
            #expect(!(try #require(String(bytes: encoded, encoding: .utf8))).contains("synthetic"))
        }
    }
}
#endif
