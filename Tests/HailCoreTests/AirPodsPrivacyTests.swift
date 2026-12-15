#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

/// #1596. Scripted transport and route, real Station intent, activation and ambient lifecycle. No hardware.
@MainActor
@Suite struct AirPodsPrivacyTests {
    private func playbackRoute(connected: Bool) -> AudioOutputRoutePolicy.Route {
        .init(category: .playback, outputs: connected ? [.bluetoothA2DP] : [.speaker], inputs: [],
              previousOutputs: connected ? [.speaker] : [.bluetoothA2DP],
              reason: connected ? .newDeviceAvailable : .oldDeviceUnavailable)
    }

    private func endCapture(_ rig: AmbientReconnectRig) async throws {
        rig.center.post(name: AVAudioEngineCapture.endedBySystem, object: nil,
                        userInfo: [AVAudioEngineCapture.endedReasonKey: "capture_ended"])
        try await waitUntil { @MainActor in !rig.controller.isOn && rig.released == 1 }
        #expect(rig.controller.listeningState == .stopped(.legacy(.systemCaptureEnded)))
    }

    private func commands(_ socket: ScriptedSocket) async throws -> [Bool] {
        try await socket.sentFrames().compactMap {
            if case .control(.setPrivacy(let on)) = $0.payload { return on }
            return nil
        }
    }

    @Test func routeChangesNeverExitPrivacyOrRestartStoppedCapture() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        try await rig.confirmInitialPrivacy()
        try await endCapture(rig)
        var state = AudioOutputRoutePolicy.State(userChoseBuiltIn: true)
        for connected in [true, false] {
            AudioOutputRouteDriver.process(playbackRoute(connected: connected), state: &state) { _ in
                Issue.record("Playback must not reconfigure the route")
            }
            #expect(state.userChoseBuiltIn)
            #expect(try await commands(rig.socket) == [true])
            #expect(rig.store.privacySwitch(rig.endpoint.id, listening: false).shown == .privateListeningUnavailable)
            #expect(!rig.controller.isOn && rig.capture.startCount == 1)
        }
        await rig.close()
        #expect(try await commands(rig.socket) == [true])
    }

    private func installController(in rig: AmbientReconnectRig, session: ManagedAudioSession? = nil,
                                   beforeEncode: (@Sendable () async -> Void)? = nil) {
        rig.controller = AmbientListeningController(
            notificationCenter: rig.center, requestPermission: { true },
            makeStreamer: { [capture = rig.capture] send in
                try await session?.activate()
                return AmbientAudioStreamer(capture: capture, maxBacklogChunks: 10, makeStreamID: { UUID() },
                                            beforeEncode: beforeEncode, send: send)
            }, releaseSession: { [weak rig] in
                await session?.deactivate()
                rig?.released += 1
            }, send: { [weak store = rig.store] in try await store?.sendAudio($0, to: $1) })
    }

    @Test func stationOffDoesNotRequireAnInputAndListeningRetriesSeparately() async throws {
        let rig = try AmbientReconnectRig()
        let backend = FakeAudioSessionBackend(inputs: [.builtIn])
        let session = ManagedAudioSession(backend: backend, preferences: .init(allowsBluetoothHFP: false),
                                          preferenceStore: VolatileAudioInputPreferenceStore())
        installController(in: rig, session: session)
        try await rig.start()
        let binding = try rig.currentBinding()
        try await rig.confirmInitialPrivacy()
        try await endCapture(rig)
        let route = playbackRoute(connected: true)
        let decision = AudioOutputRoutePolicy.routeChange(route, state: .init(userChoseBuiltIn: true))
        #expect(decision.state.userChoseBuiltIn && decision.reason == .keepalive)
        await backend.replaceInputs([])
        await session.handle(.routeChanged)
        try await exitUsingStation(rig, binding: binding, backend: backend)
        await rig.controller.turnOn(for: binding)
        #expect(rig.controller.listeningState == .stopped(.legacy(.captureStartFailed)))
        #expect(rig.controller.stopReason?.contains("No supported microphone") == true)
        #expect(rig.store.privacySwitch(binding.hostID).shown == .confirmedNotPrivate)
        await backend.replaceInputs([.hfp, .builtIn])
        await rig.controller.turnOn(for: binding)
        #expect(await backend.selectedInput == .builtIn)
        #expect(await backend.configurations == [false, false, false])
        #expect(rig.controller.isListening && rig.capture.startCount == 2)
        #expect(try await commands(rig.socket) == [true, false])
        await rig.close()
    }

    private func exitUsingStation(_ rig: AmbientReconnectRig, binding: AmbientAudioBinding,
                                  backend: FakeAudioSessionBackend) async throws {
        let owner = PrivacySettingsFixture(connections: rig.store, host: binding.hostID)
        let station = StationScreenPrivacy(displayedHost: binding.hostID, binding: binding,
                                           liveBinding: rig.controller.binding, settings: owner.privacySettingsState())
        #expect(station.intent == .privacy(false, host: binding.hostID, generation: binding.connectionGeneration))
        await rig.controller.turnOn(for: binding)
        #expect(await backend.activationHistory == [true, false])
        #expect(try await commands(rig.socket) == [true])
        let intent = try #require(station.intent)
        owner.performPrivacySettings(intent)
        try await waitUntil { try await self.commands(rig.socket) == [true, false] }
        #expect(owner.privacySettingsState().privacy.pending)
        #expect(!owner.privacySettingsState().canRequestPrivacy)
        #expect(rig.store.showsPrivacySwitch(binding.hostID, listening: false))
        let request = try #require(rig.store.privacyLocal[binding.hostID]?.request)
        let retry = owner.privacySettingsState(now: request.at.addingTimeInterval(PrivacySwitchStatus.pendingTimeout))
        #expect(retry.canRequestPrivacy && retry.privacy.shown == .privateListeningUnavailable)
        await rig.controller.turnOn(for: binding)
        #expect(await backend.activationHistory == [true, false])
        try await rig.socket.push(.duckMode(on: false, reason: "device"))
        try await waitUntil { @MainActor in owner.privacySettingsState().privacy.shown == .confirmedNotPrivate }
        #expect(!rig.controller.isOn && rig.capture.startCount == 1)
        #expect(!owner.privacySettingsState().canRequestPrivacy)
    }

    @Test func confirmationAfterLocalStopStillOffersExitOnlyOnThatConnection() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        let host = rig.endpoint.id
        try await rig.store.setPrivacy(on: true, host: host)
        try await endCapture(rig)
        #expect(!rig.store.privacySwitch(host, listening: false).isPrivate)
        try await rig.socket.push(.duckMode(on: true, reason: "device"))
        try await waitUntil { @MainActor in rig.store.privacySwitch(host).isPrivate }
        #expect(rig.store.showsPrivacySwitch(host, listening: false))
        await rig.close()
        #expect(!rig.store.showsPrivacySwitch(host, listening: false))
    }

    @Test func privateStopDiscardsTheEncoderTailBeforeOffIsAvailable() async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        // Less than a packet. Ordinary teardown would send a final segment from this buffer.
        try rig.capture.yield(sineBuffer(frames: 2_400))
        try await rig.confirmInitialPrivacy()
        await rig.controller.turnOff()
        #expect(rig.store.showsPrivacySwitch(rig.endpoint.id, listening: false))
        try await rig.store.setPrivacy(on: false, host: rig.endpoint.id)
        #expect(try await audioFrames(rig.socket).isEmpty)
        #expect(try await commands(rig.socket) == [true, false])
        await rig.close()
    }

    @Test(arguments: [false, true])
    func privateNoticeDuringActivationPreventsCaptureAndSurvivesStartFailure(inputUnavailable: Bool) async throws {
        let rig = try AmbientReconnectRig()
        try await rig.start()
        let binding = try rig.currentBinding()
        try await endCapture(rig)
        let activation = SleepGate()
        rig.activationGate = activation
        rig.failStart = inputUnavailable
        let retry = Task { await rig.controller.turnOn(for: binding) }
        try await waitUntil { await activation.isWaiting() }
        try await rig.socket.push(.duckMode(on: true, reason: "voice"))
        try await waitUntil { @MainActor in rig.store.privacySwitch(binding.hostID).isPrivate }
        await activation.fire()
        await retry.value
        #expect(rig.capture.startCount == 1 && !rig.controller.isOn)
        #expect(rig.store.showsPrivacySwitch(binding.hostID, listening: false))
        #expect(try await commands(rig.socket).isEmpty)
        try await rig.store.setPrivacy(on: false, host: binding.hostID)
        #expect(try await commands(rig.socket) == [false])
        await rig.close()
    }
}

extension AirPodsPrivacyTests {
    @Test(arguments: [false, true])
    func lateVoiceEntryRevokesOnlyPrivateDrains(voiceEntry: Bool) async throws {
        let rig = try AmbientReconnectRig()
        let encoder = SleepGate()
        installController(in: rig, beforeEncode: { try? await encoder.sleep(.zero) })
        try await rig.start()
        let host = rig.endpoint.id
        try rig.capture.yield(sineBuffer(frames: 14_400))
        try await waitUntil { await encoder.isWaiting() }
        rig.center.post(name: AVAudioEngineCapture.endedBySystem, object: nil,
                        userInfo: [AVAudioEngineCapture.endedReasonKey: "capture_ended"])
        try await waitUntil { @MainActor in !rig.controller.isOn && rig.capture.stopCount > 0 }
        #expect(!rig.store.showsPrivacySwitch(host, listening: false))
        if voiceEntry {
            try await rig.socket.push(.duckMode(on: true, reason: "voice"))
            try await waitUntil { @MainActor in rig.store.showsPrivacySwitch(host, listening: false) }
            try await rig.store.setPrivacy(on: false, host: host)
            try await rig.socket.push(.duckMode(on: false, reason: "device"))
            try await waitUntil { @MainActor in rig.store.privacySwitch(host).shown == .confirmedNotPrivate }
        }
        #expect(rig.released == 0)
        await encoder.fire()
        try await waitUntil { @MainActor in rig.released == 1 }
        #expect(try await audioFrames(rig.socket).isEmpty == voiceEntry)
        #expect(try await commands(rig.socket) == (voiceEntry ? [false] : []))
        await rig.close()
    }
}
#endif
