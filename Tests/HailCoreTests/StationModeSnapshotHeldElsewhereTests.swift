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

        let request = try await requestOff(on: ready)
        #expect(store.privacySwitch(host, now: request.at).pending)
        #expect(store.privacySwitch(host, now: request.at).shown == .unconfirmed)
        #expect(try await audioFrames(socket).isEmpty)

        // The other holder releases Privacy without a notice to Station. The first segment starts publicly.
        try await store.sendAudio(ambientSegment(), to: binding)
        #expect(try await audioFrames(socket).count == 1)
        let afterTimeout = request.at.addingTimeInterval(PrivacySwitchStatus.pendingTimeout)
        let unknown = store.privacySwitch(host, now: afterTimeout)
        #expect(!unknown.pending && unknown.shown == .unconfirmed && !unknown.isPrivate)
        #expect(store.duckMode[host]?.isOn(now: afterTimeout) == true)
        #expect(!permitsNewSpeech(on: ready, binding: binding))

        if live != .none {
            let on = live == .privacyOn
            try await socket.push(.duckMode(on: on, reason: "voice"))
            let expected: PrivacySwitchStatus.Shown = on ? .confirmedPrivate : .confirmedNotPrivate
            try await waitUntil { @MainActor in store.privacySwitch(host).shown == expected }
            #expect(store.privacyLocal[host]?.request == nil)
            #expect(store.snapshots[host]?.connectionGeneration == binding.connectionGeneration)
            #expect(permitsNewSpeech(on: ready, binding: binding) == !on)
        }
        #expect(try await privacyCommands(on: socket) == [.control(.setPrivacy(on: false))])
        await store.disconnect(host)
    }

    @Test(arguments: [true, false])
    func heldElsewhereAfterLiveConfirmationKeepsExistingBehavior(liveOn: Bool) async throws {
        let ready = try await readyStore()
        let (store, host, socket) = (ready.store, ready.endpoint.id, ready.socket)
        let binding = try #require(store.ambientBinding(host: host, targetID: CardsArrivalRig.target.id))
        store.ambientStreaming = true
        try await store.sendAudio(ambientSegment(), to: binding)
        try await socket.push(.duckMode(on: liveOn, reason: "device"))
        let expected: PrivacySwitchStatus.Shown = liveOn ? .confirmedPrivate : .confirmedNotPrivate
        try await waitUntil { @MainActor in store.privacySwitch(host).shown == expected }

        _ = try await requestOff(on: ready)
        #expect(store.privacySwitch(host).shown == .confirmedPrivate)
        #expect(store.privacyLocal[host]?.request == nil)
        #expect(try await privacyCommands(on: socket) == [.control(.setPrivacy(on: false))])
        await store.disconnect(host)
    }

    enum LiveNotice: CaseIterable { case none, privacyOn, privacyOff }

    private func requestOff(on ready: HostConnectionStoreAmbientBindingTests.ReadyStore)
        async throws -> PrivacyRequest {
        let (store, host, socket) = (ready.store, ready.endpoint.id, ready.socket)
        try await store.setPrivacy(on: false, host: host)
        let request = try #require(store.privacyLocal[host]?.request)
        #expect(try await privacyCommands(on: socket) == [.control(.setPrivacy(on: false))])
        try await socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        try await waitUntil { @MainActor in store.duckMode[host]?.reason == "held_elsewhere" }
        return request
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

    private func permitsNewSpeech(on ready: HostConnectionStoreAmbientBindingTests.ReadyStore,
                                  binding: AmbientAudioBinding) -> Bool {
        let update = UUID()
        let descriptor = ReplyDescriptor(id: update, hostID: "host", targetID: binding.targetID, audioStreamID: UUID(),
                                         priority: .background, sessionUpdateID: update)
        let event = HostReplyEvent(endpointID: binding.hostID, frame: Frame(
            timestamp: 1, target: binding.targetID, source: "host",
            payload: .control(.sessionUpdate(update: update, session: "Synthetic", priority: "action",
                                             text: "Synthetic decision.", card: "Choose an option."))))
        HostNoticeOrigin.$generation.withValue(binding.connectionGeneration) {
            ready.store.recordSessionUpdateSpeech(event, allowed: true)
        }
        return ready.store.permitsProactiveSpeech(binding.hostID, generation: binding.connectionGeneration,
                                                  descriptor: descriptor)
    }
}
