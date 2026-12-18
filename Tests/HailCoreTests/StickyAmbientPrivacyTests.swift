import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite(.serialized) struct StickyAmbientPrivacyTests {
    #if os(macOS)
    @Test func failedPrivacyOnKeepsCaptureStoppedAndOffersRetryInSettingsAndRail() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        let rig = device.rig
        let transport = PendingPrivacyWrite(socket: rig.socket)
        rig.transport = transport
        try await device.connect()
        let binding = try device.binding
        let host = binding.hostID
        let settings = PrivacySettingsFixture(connections: rig.store, host: host)
        await device.owner.turnOn(for: binding)
        let enter = PrivacySettingsIntent.privacy(true, host: host, generation: binding.connectionGeneration)
        settings.performPrivacySettings(enter)
        defer { transport.release.continuation.finish() }
        try await waitUntil { await transport.waitingToWrite }
        #expect(!device.owner.isListening && !settings.privacySettingsState().canRequestPrivacy)
        transport.release.continuation.finish() // Fail just the first On send, leaving the socket ready.
        try await waitUntil { @MainActor in settings.privacySettingsState().failure != nil && !device.owner.isOn }
        #expect(try device.binding == binding)
        #expect(rig.store.privacySwitch(host).shown == .confirmedNotPrivate)
        try await device.refresh()
        await device.owner.turnOn(for: binding)
        await device.owner.moveConversationHere(for: binding)
        #expect(!device.owner.isOn && device.capture.startCount == 1 && device.saved)
        #expect(settings.privacySettingsState().canRequestPrivacy)
        let retry = try #require(rail(device, settings, binding).intent)
        #expect(retry == enter)
        settings.performPrivacySettings(retry)
        try await waitUntil { @MainActor in settings.privacySettingsState().privacy.pending }
        #expect(rail(device, settings, binding).intent == nil)
        try await confirmEntryAndExit(device, settings, binding)
        await device.close()
    }

    private func rail(_ device: StickyAmbientDevice, _ settings: PrivacySettingsFixture,
                      _ binding: AmbientAudioBinding) -> StationScreenPrivacy {
        StationScreenPrivacy(displayedHost: binding.hostID, binding: binding, liveBinding: device.owner.binding,
                             settings: settings.privacySettingsState())
    }

    private func confirmEntryAndExit(_ device: StickyAmbientDevice, _ settings: PrivacySettingsFixture,
                                     _ binding: AmbientAudioBinding) async throws {
        try await waitUntil {
            try await device.rig.socket.sentFrames().contains { $0.payload == .control(.setPrivacy(on: true)) }
        }
        try await device.confirmPrivacy(true)
        try await device.refresh()
        #expect(!device.owner.isOn && !device.owner.canStart(binding))
        let exit = try #require(rail(device, settings, binding).intent)
        #expect(exit == .privacy(false, host: binding.hostID, generation: binding.connectionGeneration))
        settings.performPrivacySettings(exit)
        try await waitUntil {
            try await device.rig.socket.sentFrames().contains { $0.payload == .control(.setPrivacy(on: false)) }
        }
        try await device.refresh()
        #expect(!device.owner.isOn && device.capture.startCount == 1)
        try await device.confirmPrivacy(false)
        try await device.refresh()
        #expect(device.owner.isListening && device.capture.startCount == 2)
    }
    #endif

    @Test(arguments: [false, true])
    func explicitStartWithoutModeSnapshotCanOpenTheFirstStream(move: Bool) async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        device.reopen()
        try await device.rig.start(listening: false)
        let binding = try device.binding
        let store = device.rig.store
        #expect(store.canSetPrivacy(binding.hostID))
        #expect(store.privacySwitch(binding.hostID).shown == .unconfirmed)
        #expect(device.owner.canStart(binding) && device.owner.canMoveConversation(to: binding))
        if move {
            await device.owner.moveConversationHere(for: binding)
        } else {
            await device.owner.turnOn(for: binding)
        }
        try #require(device.owner.isListening && device.saved)
        #expect(try await !device.nextSegment().isResume)
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(!device.owner.canStart(binding) && !device.owner.canMoveConversation(to: binding))
        await device.close()
    }

    @Test func relaunchWithoutModeSnapshotWaitsForConfirmedOff() async throws {
        let first = try StickyAmbientDevice()
        defer { first.clean() }
        try await first.connect()
        await first.owner.turnOn(for: try first.binding)
        let restarted = try StickyAmbientDevice(suite: first.suite)
        restarted.reopen()
        try await restarted.rig.start(listening: false)
        try await restarted.refresh()
        #expect(restarted.saved && !restarted.owner.isOn && restarted.capture.startCount == 0)
        #expect(try restarted.owner.canMoveConversation(to: restarted.binding))
        try await restarted.confirmPrivacy(false)
        try await restarted.refresh()
        #expect(restarted.owner.isListening && restarted.capture.startCount == 1)
        #expect(try await restarted.nextSegment().isResume)
        await restarted.close()
        await first.close()
    }

    @Test func reconnectWithoutSetPrivacyAutomaticallyRestoresStickyCapture() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        let rig = device.rig
        rig.capabilities.removeAll { $0 == DuckMode.privacySwitchCapability }
        device.reopen()
        try await rig.start(listening: false)
        let original = try device.binding
        await device.owner.turnOn(for: original)
        #expect(try await !device.nextSegment().isResume)
        try await rig.drop()
        #expect(device.saved && device.owner.reconnect.isPending)
        try await rig.reconnect(selectTarget: false)
        try await rig.confirmAutomaticSelection()
        try await waitUntil { @MainActor in device.owner.binding != original }
        #expect(!rig.store.canSetPrivacy(original.hostID))
        #expect(device.saved && device.owner.ambientEnabled)
        try #require(device.owner.isListening && device.capture.startCount == 1)
        #expect(try await device.nextSegment().isResume)
        await device.close()
    }

    @Test func reconnectWithoutModeSnapshotCannotAutomaticallySendAudio() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        await device.owner.turnOn(for: try device.binding)
        _ = try await device.nextSegment()
        try await device.rig.drop()
        device.rig.capabilities.removeAll { $0 == ModeSnapshot.capability }
        try await device.rig.reconnect(selectTarget: false)
        try await device.rig.confirmAutomaticSelection()
        try await waitUntil { @MainActor in !device.owner.isOn }
        try await device.refresh()
        #expect(device.saved && !device.owner.isListening)
        #expect(try device.owner.canMoveConversation(to: device.binding))
        try await device.rig.expectNoRestoredPCM()
        await device.close()
    }
}
