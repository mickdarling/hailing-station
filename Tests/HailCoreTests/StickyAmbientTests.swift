import Foundation
import HailProtocol
import Testing
@testable import HailCore

/// Two independent defaults domains and scripted sockets. No hardware, actual host or speech backend.
@MainActor
@Suite(.serialized) struct StickyAmbientTests {
    @Test func movingFromAToBAndBackYieldsCaptureWithoutChangingEitherSwitch() async throws {
        let first = try StickyAmbientDevice()
        let second = try StickyAmbientDevice()
        defer { first.clean(); second.clean() }
        try await first.connect()
        try await second.connect()
        await first.owner.turnOn(for: try first.binding)
        await second.owner.moveConversationHere(for: try second.binding)
        try await first.displace(to: "pad")
        #expect(first.owner.ambientEnabled && second.owner.ambientEnabled)
        #expect(first.saved && second.saved)
        #expect(!first.owner.isOn && second.owner.isListening)
        #expect(first.capture.stopCount > 0)
        let passive = ListeningSettingsState(controller: first.owner)
        #expect(passive.request == .on && passive.activity == .movedAway)
        #expect(passive.detail == "Ambient armed. Listening moved to iPad.")

        // Foregrounding or reopening a displaced Station cannot contest the other device.
        try await first.refresh()
        first.reopen()
        try await first.refresh()
        #expect(first.owner.handoff == .movedAway(to: "pad"))
        #expect(first.owner.ambientEnabled && !first.owner.isOn && first.capture.startCount == 0)
        let binding = try first.binding
        #expect(first.owner.canMoveConversation(to: binding))
        await first.owner.moveConversationHere(for: binding)
        try await second.displace(to: "phone")
        #expect(first.owner.isListening && !second.owner.isOn)
        #expect(!first.owner.canMoveConversation(to: binding))
        #expect(first.saved && second.saved && second.owner.ambientEnabled)
        #expect(second.owner.handoff == .movedAway(to: "phone"))
        #expect(try await !first.nextSegment().isResume)
        await first.close()
        await second.close()
    }

    @Test func explicitOffWhileDisplacedSurvivesRestartAndMove() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        await device.owner.turnOn(for: try device.binding)
        try await device.displace(to: "mac")
        await device.owner.turnOff()
        #expect(!device.saved && device.owner.handoff == nil)
        device.reopen()
        try await device.refresh()
        await device.owner.moveConversationHere(for: try device.binding)
        #expect(!device.owner.ambientEnabled && !device.owner.isOn && device.capture.startCount == 0)
        await device.owner.turnOn(for: try device.binding)
        #expect(device.owner.isListening && device.saved)
        await device.owner.turnOff()
        #expect(!device.saved && !device.owner.isListening)
        await device.close()
    }

    @Test func activeRestartUsesResumeAndRequiresForegroundAndCurrentDestination() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let current = try device.binding
        await device.owner.turnOn(for: current)
        let first = try await device.nextSegment()
        #expect(!first.isResume)
        // Simulate a new launch with the saved domain and a newly confirmed socket.
        let restarted = try StickyAmbientDevice(suite: device.suite)
        try await restarted.connect()
        await restarted.owner.update(binding: current, scene: .active)
        await restarted.owner.update(binding: try restarted.binding, scene: .background)
        #expect(!restarted.owner.isOn && restarted.capture.startCount == 0)
        try await restarted.refresh()
        #expect(restarted.owner.isListening && restarted.capture.startCount == 1)
        #expect(try await restarted.nextSegment().isResume)
        await restarted.close()
        await device.close()
    }

    @Test(arguments: [true, false])
    func privacyImmediatelyCutsCaptureAndRequiresConfirmedExit(keepEnabled: Bool) async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        await device.owner.turnOn(for: try device.binding)
        try await device.rig.store.setPrivacy(on: true, host: device.rig.endpoint.id)
        #expect(!device.owner.isListening && device.capture.stopCount > 0)
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(device.saved && device.owner.listeningState == .stopped(.privacyStop))
        if !keepEnabled { await device.owner.turnOff() }
        try await device.refresh()
        await device.owner.moveConversationHere(for: try device.binding)
        try device.capture.yield(sineBuffer())
        #expect(device.capture.discardedCount == 1 && device.capture.startCount == 1)
        #expect(try await audioFrames(device.rig.socket).isEmpty)
        try await device.rig.store.setPrivacy(on: false, host: device.rig.endpoint.id)
        try await device.refresh()
        #expect(!device.owner.isOn)
        try await device.confirmPrivacy(false)
        try await device.refresh()
        #expect(device.owner.isListening == keepEnabled && device.saved == keepEnabled)
        #expect(device.capture.startCount == (keepEnabled ? 2 : 1))
        await device.close()
    }

    @Test func privateLaunchCannotOpenCaptureEvenWithASavedActiveRun() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        await device.owner.turnOn(for: try device.binding)
        let restarted = try StickyAmbientDevice(suite: device.suite)
        try await restarted.connect(privateMode: true)
        try await restarted.refresh()
        await restarted.owner.turnOn(for: try restarted.binding)
        #expect(restarted.owner.ambientEnabled && !restarted.owner.isOn && restarted.capture.startCount == 0)
        #expect(restarted.rig.store.showsPrivacySwitch(restarted.rig.endpoint.id, listening: false))
        try await restarted.confirmPrivacy(false)
        try await restarted.refresh()
        #expect(restarted.owner.isListening)
        await restarted.close()
        await device.close()
    }

    @Test(arguments: [false, true])
    func reconnectRespectsTheNewPrivacySnapshot(privateMode: Bool) async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let original = try device.binding
        await device.owner.turnOn(for: original)
        _ = try await device.nextSegment()
        try await device.rig.drop()
        #expect(device.saved && device.owner.reconnect.isPending)
        try await device.rig.reconnect(selectTarget: false, mode: .duckMode(on: privateMode))
        if privateMode {
            try await waitUntil { @MainActor in !device.owner.isOn }
            #expect(!device.owner.isListening && device.capture.stopCount > 0)
            try await device.rig.expectNoRestoredPCM()
        } else {
            try await device.rig.confirmAutomaticSelection()
            try await waitUntil { @MainActor in device.owner.binding != original }
            #expect(device.owner.isListening && device.capture.startCount == 1)
            #expect(try await device.nextSegment().isResume)
        }
        #expect(device.owner.ambientEnabled && device.saved)
        await device.close()
    }
}
