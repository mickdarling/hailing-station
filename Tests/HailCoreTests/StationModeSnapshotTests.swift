import AVFAudio
import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite struct StationModeSnapshotTests {
    @Test(arguments: [false, true])
    func snapshotConfirmsModesWithoutSendingPrivacyOnConnectOrReconnect(firstPrivacy: Bool) async throws {
        let endpoint = try endpoint()
        let first = ScriptedSocket()
        let replacement = ScriptedSocket()
        let connector = ScriptedConnector()
        await connector.enqueue(.socket(first), for: endpoint.url)
        await connector.enqueue(.socket(replacement), for: endpoint.url)
        let store = HostConnectionStore(connector: connector, negotiationScheduler: { _, _ in }, sleep: { _ in })
        await store.upsert(endpoint)
        await store.connect(endpoint.id)

        let firstGeneration = try await confirmSnapshot(first, privacy: firstPrivacy, store: store, host: endpoint.id)
        await first.fail()
        let replacementGeneration = try await confirmSnapshot(
            replacement, privacy: !firstPrivacy, store: store, host: endpoint.id
        )
        #expect(firstGeneration != replacementGeneration)
        await store.disconnect(endpoint.id)
        for socket in [first, replacement] {
            #expect(try await privacyFrames(on: socket).isEmpty)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func publicAmbientRecoveryDoesNotReassertSnapshotPrivacy(privacy: Bool, paused: Bool) async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        let first = rig.socket
        try await rig.socket.push(.duckMode(on: false))
        try await waitUntil { @MainActor in rig.store.duckMode[rig.endpoint.id]?.on == false }
        if paused {
            rig.center.post(name: AVAudioEngineCapture.endedBySystem, object: nil, userInfo: [
                AVAudioEngineCapture.endedCauseKey: AVAudioEngineCapture.interruptionCause
            ])
            try await waitUntil { @MainActor in rig.controller.pausedReason != nil && rig.released == 1 }
        }
        try await rig.drop()
        #expect(rig.controller.reconnect.isPending)

        let replacement = ScriptedSocket()
        try await reconnect(rig, socket: replacement, transport: replacement, privacy: privacy)
        // Binding renewal without a confirmation exercises the public restore branch.
        #expect(rig.controller.binding == (try rig.currentBinding()))
        try await waitUntil { @MainActor in rig.controller.isListening }
        try await rig.feed()
        #expect(rig.notices.map(\.outcome) == [.applied])
        #expect(rig.store.duckMode[rig.endpoint.id]?.on == privacy)
        await rig.close()
        for socket in [first, replacement] {
            #expect(try await privacyFrames(on: socket).isEmpty)
        }
    }

    @Test func snapshotPrivacyDoesNotBecomeRestoreIntentWhenTheReplacementDrops() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        try await rig.drop()
        let replacement = ScriptedSocket()
        try await reconnect(rig, socket: replacement, transport: replacement, privacy: true, select: false)
        try await waitUntil { try await rig.selectionPing(after: 0) != nil }
        try await rig.drop()
        try await rig.reconnect()
        #expect(rig.notices.map(\.outcome) == [.interrupted, .applied])
        await rig.close()
        for socket in [replacement, rig.socket] {
            #expect(try await privacyFrames(on: socket).isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func privateAmbientRecoveryStillWaitsForPostSendConfirmation(privacy: Bool) async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        try await rig.confirmInitialPrivacy()
        let old = rig.controller.binding
        try await rig.drop()

        let replacement = ScriptedSocket()
        let host = AmbientPrivacyHost(base: replacement)
        try await reconnect(rig, socket: replacement, transport: host, privacy: privacy)
        try await waitUntil { await host.receivedRequest() }
        #expect(rig.controller.reconnect.isPending && rig.controller.binding == old)
        try rig.discardWhileWaiting()
        try await rig.expectNoRestoredPCM()

        try await host.answer()
        try await waitUntil { @MainActor in rig.controller.binding != old }
        try await rig.feed()
        #expect(rig.notices.map(\.outcome) == [.applied])
        #expect(await host.audioBeforeConfirmation() == 0)
        await rig.close()
        await host.expectExactlyOnePrivacyOn()
    }

    private func reconnect(
        _ rig: AmbientReconnectRig, socket: ScriptedSocket, transport: any WebSocketTransport, privacy: Bool,
        select: Bool = true
    ) async throws {
        rig.socket = socket
        await rig.connector.enqueue(.socket(transport), for: rig.endpoint.url)
        try await socket.push(snapshotHelloWithAmbient)
        try await socket.push(.duckMode(on: privacy))
        try await socket.push(.mediaMode(on: false))
        try await socket.push(.targets([rig.target]))
        await rig.retry.fire()
        try await waitUntil { @MainActor in rig.store.snapshots[rig.endpoint.id]?.receivedTargetList == true }
        #expect(rig.store.duckMode[rig.endpoint.id]?.on == privacy)
        if select { try await rig.confirmAutomaticSelection() }
    }

    @Test func legacyHostReachesReadyWithModesUnknown() async throws {
        let endpoint = try endpoint()
        let socket = ScriptedSocket()
        let connector = ScriptedConnector()
        await connector.enqueue(.socket(socket), for: endpoint.url)
        let store = HostConnectionStore(connector: connector, negotiationScheduler: { _, _ in })
        await store.upsert(endpoint)
        await store.connect(endpoint.id)
        try await socket.push(hostHello())

        try await waitUntil { @MainActor in store.snapshots[endpoint.id]?.state == .ready }
        #expect(store.privacySwitch(endpoint.id).shown == .unconfirmed)
        #expect(store.duckMode[endpoint.id] == nil)
        #expect(store.mediaMode[endpoint.id] == nil)
        try await socket.push(.targets([]))
        try await waitUntil { @MainActor in store.snapshots[endpoint.id]?.receivedTargetList == true }
        await store.disconnect(endpoint.id)
    }

    private func confirmSnapshot(
        _ socket: ScriptedSocket, privacy: Bool, store: HostConnectionStore, host: HostEndpoint.Identifier
    ) async throws -> UUID {
        try await waitUntil { try await !socket.sentFrames().isEmpty }
        let sentHello = try await socket.sentFrames().first?.payload
        if case .control(.hello(let info)) = sentHello {
            #expect(info.capabilities.contains(ModeSnapshot.capability))
        } else { Issue.record("expected Station's hello first") }

        let negotiating = try #require(store.snapshots[host])
        #expect(negotiating.state == .negotiating)
        #expect(store.duckMode[host] == nil && store.mediaMode[host] == nil)
        try await socket.push(stationSnapshotHello)
        try await socket.push(.duckMode(on: privacy))
        try await socket.push(.mediaMode(on: false))

        try await waitUntil { @MainActor in store.snapshots[host]?.state == .ready }
        #expect(store.snapshots[host]?.connectionGeneration == negotiating.connectionGeneration)
        #expect(store.privacySwitch(host).shown == (privacy ? .confirmedPrivate : .confirmedNotPrivate))
        #expect(store.duckMode[host] == DuckModeStatus(on: privacy))
        #expect(store.mediaMode[host] == MediaModeStatus(on: false))
        try await socket.push(.targets([]))
        try await waitUntil { @MainActor in store.snapshots[host]?.receivedTargetList == true }
        return negotiating.connectionGeneration
    }
}

let stationSnapshotHello = ControlPayload.hello(HelloInfo(
    versions: [ProtocolVersion.current], capabilities: [ModeSnapshot.capability, DuckMode.privacySwitchCapability],
    deviceName: "Mac"
))

private let snapshotHelloWithAmbient = ControlPayload.hello(HelloInfo(
    versions: [ProtocolVersion.current], capabilities: [ModeSnapshot.capability, DuckMode.privacySwitchCapability,
                                                       "ping", "select_target", "stream_audio"],
    deviceName: "Mac"
))

private func privacyFrames(on socket: ScriptedSocket) async throws -> [Frame] {
    try await socket.sentFrames().dropFirst().filter {
        if case .control(.setPrivacy) = $0.payload { true } else { false }
    }
}
