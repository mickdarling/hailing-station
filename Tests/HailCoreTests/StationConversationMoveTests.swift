#if os(macOS)
import HailProtocol
import Testing
@testable import HailCore

/// Exercises the native rail's decision with a scripted connection and isolated device preferences.
@MainActor
@Suite(.serialized) struct StationConversationMoveTests {
    @Test func foregroundAfterSavedOffOffersEnableAndMoveWithoutSilentlyArming() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let rig = device.rig
        await device.owner.turnOn(for: try device.binding)
        try await device.displace(to: "mac")
        await device.owner.turnOff()
        device.reopen()
        let old = try device.binding
        await device.owner.update(binding: old, scene: .background)
        #expect(StationConversationMove(controller: device.owner, binding: old) == nil)
        try await rig.drop()
        try await rig.reconnect(mode: .duckMode(on: false))
        try await device.refresh()
        let current = try device.binding
        #expect(StationConversationMove(controller: device.owner, binding: old) == nil)
        let action = try #require(StationConversationMove(controller: device.owner, binding: current))
        #expect(action.requiresEnable && !device.saved)
        await action.perform(in: rig.store, at: current, enabling: false)
        #expect(!device.saved && device.capture.startCount == 0)
        await action.perform(in: rig.store, at: current, enabling: true)
        #expect(device.saved && device.owner.isListening)
        #expect(try await !device.nextSegment().isResume)
        #expect(StationConversationMove(controller: device.owner, binding: current) == nil)
        await device.close()
    }

    @Test func confirmationCannotFollowAReconnectOrOverridePrivacy() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let rig = device.rig
        await device.owner.turnOff()
        let old = try #require(StationConversationMove(controller: device.owner, binding: try device.binding))
        try await rig.drop()
        try await rig.reconnect(mode: .duckMode(on: false))
        let current = try device.binding
        await old.perform(in: rig.store, at: current, enabling: true)
        #expect(!device.saved && device.capture.startCount == 0)
        let action = try #require(StationConversationMove(controller: device.owner, binding: current))
        try await rig.store.setPrivacy(on: true, host: current.hostID)
        #expect(StationConversationMove(controller: device.owner, binding: current) == nil)
        try await device.confirmPrivacy(true)
        await action.perform(in: rig.store, at: current, enabling: true)
        #expect(!device.saved && device.capture.startCount == 0)
        await device.close()
    }

    @Test func armedDeviceCanMoveFromMacInOneTap() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let binding = try device.binding
        await device.owner.turnOn(for: binding)
        try await device.displace(to: "mac")
        // A returning Station opens a fresh capture while the displaced stream finishes draining.
        device.reopen()
        try await device.refresh()
        let action = try #require(StationConversationMove(controller: device.owner, binding: binding))
        #expect(!action.requiresEnable && !device.owner.isOn)
        await action.perform(in: device.rig.store, at: binding, enabling: false)
        #expect(device.owner.isListening && device.saved)
        #expect(try await !device.nextSegment().isResume)
        await device.close()
    }
}
#endif
