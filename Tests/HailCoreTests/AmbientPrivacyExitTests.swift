#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

/// #1644. Scripted loopback transport and two synthetic inputs. No microphone or installed daemon.
@MainActor
@Suite(.serialized) struct AmbientPrivacyExitTests {
    private func establishLiveStream(on device: StickyAmbientDevice) async throws -> AudioPayload {
        let first = try await device.nextSegment()
        let socket = device.rig.socket
        // ScriptedSocket records a frame before send returns. The serial sender cannot write the next
        // segment until transportSent has recorded the first one on the controller.
        try await waitUntil {
            try await audioFrames(socket).contains { frame in
                guard case .audio(let audio) = frame.payload else { return false }
                return audio.streamID == first.streamID && audio.sequence > first.sequence
            }
        }
        return first
    }

    @Test func onlyConfirmedExitAudioContinuesTheLiveMacStream() async throws {
        let device = try StickyAmbientDevice(), exit = FakeAudioCapture()
        defer { device.clean() }
        device.rig.capabilities.append(AudioPayload.privacyExitCapability)
        try await device.connect()
        device.owner.privacyExit.makeCapture = { exit }
        let binding = try device.binding, host = binding.hostID
        let store = device.rig.store, socket = device.rig.socket
        await device.owner.turnOn(for: binding)
        let first = try await establishLiveStream(on: device)
        try await store.setPrivacy(on: true, host: host)
        #expect(device.capture.stopCount > 0 && exit.startCount == 0)
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(exit.startCount == 1 && store.privacyBlocksCapture(host))
        #expect(device.owner.captureBinding == binding && device.owner.canStopListening)
        #expect(device.owner.isListeningForPrivacyExit)
        #expect(store.privacySwitch(host, listening: false).shown == .confirmedPrivate)
        let before = try await audioFrames(socket).count
        for index in 0..<6 { try exit.yield(sineBuffer(offset: index * 4_800)) }
        try await waitUntil { try await audioFrames(socket).count > before }
        let frames = try await audioFrames(socket)
        for frame in frames.dropFirst(before) {
            guard case .audio(let audio) = frame.payload else { throw SocketTestError.unavailable }
            #expect(audio.privacyExitOnly && audio.streamID == first.streamID && audio.sequence > first.sequence)
            #expect(!audio.isResume && !audio.isFinal && audio.reply == nil)
        }
        try await socket.push(.duckMode(on: false, reason: "voice"))
        try await waitUntil { @MainActor in exit.stopCount > 0 }
        try await device.refresh()
        #expect(device.owner.isListening && device.saved)
        let resumed = try await device.nextSegment()
        #expect(resumed.isResume && resumed.streamID != first.streamID && !resumed.privacyExitOnly)
        await device.close()
    }

    @Test func privacyWhileTheFirstSendIsPendingCannotArmExitAudio() async throws {
        let device = try StickyAmbientDevice(), exit = FakeAudioCapture()
        defer { device.clean() }
        let rig = device.rig, socket = rig.socket
        rig.capabilities.append(AudioPayload.privacyExitCapability)
        try await device.connect()
        device.owner.privacyExit.makeCapture = { exit }
        await device.owner.turnOn(for: try device.binding)
        await socket.holdSends()
        do {
            _ = try await device.nextSegment()
            let request = Task { try await rig.store.setPrivacy(on: true, host: rig.endpoint.id) }
            try await waitUntil {
                try await socket.sentFrames().contains { $0.payload == .control(.setPrivacy(on: true)) }
            }
            await socket.releaseSends()
            try await request.value
        } catch {
            await socket.releaseSends()
            throw error
        }
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(exit.startCount == 0 && device.owner.captureBinding == nil)
        #expect(rig.store.privacyBlocksCapture(rig.endpoint.id))
        #expect(rig.store.privacySwitch(rig.endpoint.id, listening: false).shown == .privateListeningUnavailable)
        await device.close()
    }

    @Test(arguments: [false, true])
    func noExitInputWithoutBothCapabilityAndLiveStream(capable: Bool) async throws {
        let device = try StickyAmbientDevice(), exit = FakeAudioCapture()
        defer { device.clean() }
        if capable { device.rig.capabilities.append(AudioPayload.privacyExitCapability) }
        try await device.connect()
        device.owner.privacyExit.makeCapture = { exit }
        await device.owner.turnOn(for: try device.binding)
        if !capable { _ = try await establishLiveStream(on: device) }
        try await device.rig.store.setPrivacy(on: true, host: device.rig.endpoint.id)
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(exit.startCount == 0 && device.capture.stopCount > 0)
        await device.close()
    }

    enum Stop: CaseIterable { case owner, drop, destination, switchOff }

    @Test func remoteHostAdvertisingExitAudioStillCannotOpenTheExitInput() async throws {
        let device = try StickyAmbientDevice(), exit = FakeAudioCapture()
        defer { device.clean() }
        let rig = device.rig
        var remote = rig.endpoint
        remote.url = try #require(URL(string: "wss://example.invalid"))
        rig.capabilities += [ModeSnapshot.capability, AudioPayload.privacyExitCapability]
        device.reopen()
        await rig.connector.enqueue(.socket(rig.socket), for: remote.url)
        await rig.store.upsert(remote)
        await rig.store.connect(remote.id)
        try await rig.handshake(rig.socket, mode: .duckMode(on: false))
        try await rig.select(restoring: false)
        device.owner.privacyExit.makeCapture = { exit }
        await device.owner.turnOn(for: try device.binding)
        _ = try await establishLiveStream(on: device)
        try await rig.confirmInitialPrivacy()
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(exit.startCount == 0 && device.capture.stopCount > 0)
        await device.close()
    }

    @Test(arguments: Stop.allCases)
    func exitInputEndsWithItsOwnerOrBinding(stop: Stop) async throws {
        let device = try StickyAmbientDevice(), exit = FakeAudioCapture()
        defer { device.clean() }
        device.rig.capabilities.append(AudioPayload.privacyExitCapability)
        try await device.connect()
        device.owner.privacyExit.makeCapture = { exit }
        await device.owner.turnOn(for: try device.binding)
        _ = try await establishLiveStream(on: device)
        try await device.rig.confirmInitialPrivacy()
        try #require(exit.startCount == 1)
        switch stop {
        case .owner: await device.owner.turnOff()
        case .drop: try await device.rig.drop()
        case .destination: await device.owner.destinationLost()
        case .switchOff: try await device.rig.store.setPrivacy(on: false, host: device.rig.endpoint.id)
        }
        try await waitUntil { @MainActor in exit.stopCount > 0 }
        #expect(device.saved == (stop != .owner))
        #expect(!device.owner.isListeningForPrivacyExit)
        await device.close()
    }
}
#endif
