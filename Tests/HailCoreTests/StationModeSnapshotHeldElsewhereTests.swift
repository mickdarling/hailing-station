import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite struct StationModeSnapshotHeldElsewhereTests {
    @Test(arguments: LiveNotice.allCases)
    func ownerOffBeforeFirstSegmentWaitsForStreamPrivacy(_ live: LiveNotice) async throws {
        let ready = try await readyStore()
        let (store, host, socket) = (ready.store, ready.endpoint.id, ready.socket)
        let binding = try #require(store.ambientBinding(host: host, targetID: CardsArrivalRig.target.id))
        store.ambientStreaming = true // Local capture has started, but no segment has reached the host.
        #expect(store.showsPrivacySwitch(host, listening: true))
        #expect(store.privacySwitch(host).shown == .confirmedPrivate)

        try await store.setPrivacy(on: false, host: host)
        let request = try #require(store.privacyLocal[host]?.request)
        #expect(store.privacySwitch(host, now: request.at).pending)
        #expect(store.privacySwitch(host, now: request.at).shown == .unconfirmed)
        #expect(try await audioFrames(socket).isEmpty)
        try await reportHeldElsewhere(on: socket, store: store, host: host)
        #expect(store.privacyLocal[host]?.request == nil)
        #expect(store.privacySwitch(host, now: request.at).shown == .unconfirmed)

        // The other holder releases Privacy without a notice to Station. The first segment starts publicly.
        try await store.sendAudio(ambientSegment(), to: binding)
        #expect(try await audioFrames(socket).count == 1)
        let afterTimeout = request.at.addingTimeInterval(PrivacySwitchStatus.pendingTimeout)
        let unknown = store.privacySwitch(host, now: afterTimeout)
        #expect(!unknown.pending && unknown.shown == .unconfirmed && !unknown.isPrivate)
        #expect(store.duckMode[host]?.isOn(now: afterTimeout) == true)
        let waitingSpeech = recordSpeech(on: store, binding: binding)
        #expect(!permitsSpeech(on: store, binding: binding, descriptor: waitingSpeech))

        if live != .none {
            let on = live == .privacyOn
            try await socket.push(.duckMode(on: on, reason: "voice"))
            let expected: PrivacySwitchStatus.Shown = on ? .confirmedPrivate : .confirmedNotPrivate
            try await waitUntil { @MainActor in store.privacySwitch(host).shown == expected }
            #expect(store.privacyLocal[host]?.request == nil)
            #expect(store.snapshots[host]?.connectionGeneration == binding.connectionGeneration)
            let speech = recordSpeech(on: store, binding: binding)
            #expect(permitsSpeech(on: store, binding: binding, descriptor: speech) == !on)
        }
        #expect(try await privacyCommands(on: socket) == [.control(.setPrivacy(on: false))])
        await store.disconnect(host)
    }

    @Test func heldElsewhereAfterLiveOnStillRequiresPrivateRestoreConfirmation() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        let (store, host, first) = (rig.store, rig.endpoint.id, rig.socket)
        let binding = try rig.currentBinding()
        try await store.sendAudio(ambientSegment(), to: binding)
        try await first.push(.duckMode(on: true, reason: "voice"))
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedPrivate }
        try await store.setPrivacy(on: false, host: host)
        #expect(store.privacySwitch(host).pending)
        try await reportHeldElsewhere(on: first, store: store, host: host)
        #expect(store.privacyLocal[host]?.request == nil)
        #expect(store.duckMode[host] == DuckModeStatus(on: true, reason: "voice"))
        #expect(store.privacySwitch(host).shown == .confirmedPrivate)
        #expect(try await privacyCommands(on: first) == [.control(.setPrivacy(on: false))])
        try await rig.drop()

        let replacement = try await rig.privateReconnect()
        try await reportHeldElsewhere(on: rig.socket, store: store, host: host)
        let staleOn = HostReplyEvent(endpointID: host, frame: Frame(
            timestamp: 1, source: "haild", payload: .control(.duckMode(on: true, reason: "device"))
        ))
        HostNoticeOrigin.$generation.withValue(binding.connectionGeneration) {
            #expect(store.receiveAmbientNotice(staleOn))
        }
        #expect(store.privacySwitch(host).shown == .unconfirmed)
        #expect(rig.controller.reconnect.isPending && rig.controller.binding == binding)
        try rig.discardWhileWaiting()
        try await rig.expectNoRestoredPCM()
        try await replacement.answer()
        try await waitUntil { @MainActor in rig.controller.binding != binding }
        try await rig.feed()
        #expect(rig.controller.binding == (try rig.currentBinding()))
        #expect(store.privacySwitch(host).shown == .confirmedPrivate)
        #expect(rig.notices.map(\.outcome) == [.applied])
        #expect(await replacement.audioBeforeConfirmation() == 0)
        #expect(try await privacyCommands(on: rig.socket) == [.control(.setPrivacy(on: true))])
        await rig.close()
    }

    @Test func heldElsewhereAfterLiveOffKeepsPublicSpeechAndRestore() async throws {
        let rig = try AmbientReconnectRig()
        rig.capabilities.append(SessionUpdateCard.audioCapability)
        try await rig.start()
        let (store, host, first) = (rig.store, rig.endpoint.id, rig.socket)
        let binding = try rig.currentBinding()
        store.ambientStreaming = true
        try await store.sendAudio(ambientSegment(), to: binding)
        try await first.push(.duckMode(on: true, reason: "device"))
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedPrivate }
        try await store.setPrivacy(on: false, host: host)
        try await first.push(.duckMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == .confirmedNotPrivate }
        let speech = recordSpeech(on: store, binding: binding)
        #expect(permitsSpeech(on: store, binding: binding, descriptor: speech))

        try await reportHeldElsewhere(on: first, store: store, host: host)
        #expect(store.privacySwitch(host).shown == .confirmedNotPrivate)
        #expect(store.duckMode[host] == DuckModeStatus(on: false, reason: "voice"))
        #expect(store.privacyLocal[host]?.request == nil)
        #expect(permitsSpeech(on: store, binding: binding, descriptor: speech))
        let newSpeech = recordSpeech(on: store, binding: binding)
        #expect(permitsSpeech(on: store, binding: binding, descriptor: newSpeech))
        try await rig.drop()
        #expect(rig.controller.reconnect.isPending)

        // The replacement never confirms Privacy. Only a public restore can renew the binding and send audio.
        try await rig.reconnect()
        #expect(rig.controller.binding == (try rig.currentBinding()))
        #expect(rig.controller.binding != binding)
        #expect(rig.notices.map(\.outcome) == [.applied])
        #expect(try await privacyCommands(on: first) == [.control(.setPrivacy(on: false))])
        #expect(try await privacyCommands(on: rig.socket).isEmpty)
        await rig.close()
    }

    enum LiveNotice: CaseIterable { case none, privacyOn, privacyOff }

    private func reportHeldElsewhere(
        on socket: ScriptedSocket, store: HostConnectionStore, host: HostEndpoint.Identifier
    ) async throws {
        try await socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        // The receive loop awaits store delivery. A subsequent Media Off proves the reply was processed.
        try await socket.push(.mediaMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in store.mediaMode[host]?.reason == "voice" }
    }

    private func privacyCommands(on socket: ScriptedSocket) async throws -> [FramePayload] {
        try await socket.sentFrames().map(\.payload).filter {
            if case .control(.setPrivacy) = $0 { true } else { false }
        }
    }

    private func readyStore() async throws -> HostConnectionStoreAmbientBindingTests.ReadyStore {
        let endpoint = try endpoint()
        let socket = ScriptedSocket()
        let connector = ScriptedConnector()
        await connector.enqueue(.socket(socket), for: endpoint.url)
        let store = HostConnectionStore(
            connector: connector, deadlineSleep: { _ in throw CancellationError() }, negotiationScheduler: { _, _ in }
        )
        await store.upsert(endpoint)
        try await socket.push(.hello(HelloInfo(versions: VersionNegotiation.supported, capabilities: [
            ModeSnapshot.capability, DuckMode.privacySwitchCapability, SessionUpdateCard.capability,
            SessionUpdateCard.audioCapability, HostConnection.streamAudioCapability, "ping", "select_target"
        ], deviceName: "Synthetic")))
        try await socket.push(.duckMode(on: true))
        try await socket.push(.mediaMode(on: false))
        try await socket.push(.targets([CardsArrivalRig.target]))
        await store.connect(endpoint.id)
        try await waitUntil { @MainActor in store.snapshots[endpoint.id]?.receivedTargetList == true }
        let ready = HostConnectionStoreAmbientBindingTests.ReadyStore(store: store, endpoint: endpoint, socket: socket)
        try await HostConnectionStoreAmbientBindingTests().select(CardsArrivalRig.target.id, on: ready)
        return ready
    }
}

private extension StationModeSnapshotHeldElsewhereTests {
    func recordSpeech(on store: HostConnectionStore, binding: AmbientAudioBinding) -> ReplyDescriptor {
        let update = UUID()
        let descriptor = ReplyDescriptor(id: update, hostID: "host", targetID: binding.targetID, audioStreamID: UUID(),
                                         priority: .background, sessionUpdateID: update)
        let event = HostReplyEvent(endpointID: binding.hostID, frame: Frame(
            timestamp: 1, target: binding.targetID, source: "host",
            payload: .control(.sessionUpdate(update: update, session: "Synthetic", priority: "action",
                                             text: "Synthetic decision.", card: "Choose an option."))))
        HostNoticeOrigin.$generation.withValue(binding.connectionGeneration) {
            store.recordSessionUpdateSpeech(event, allowed: true)
        }
        return descriptor
    }

    func permitsSpeech(on store: HostConnectionStore, binding: AmbientAudioBinding,
                       descriptor: ReplyDescriptor) -> Bool {
        store.permitsProactiveSpeech(binding.hostID, generation: binding.connectionGeneration, descriptor: descriptor)
    }
}
