#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

/// Script the host's #941 response to a Mac switching Off while a phone still holds Privacy.
@MainActor
@Suite(.serialized) struct CrossDevicePrivacyOffTests {
    @Test func desktopRetriesOffWithoutPreArmingOrStartingCapture() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect(privateMode: true)
        let binding = try device.binding
        let host = binding.hostID
        let settings = PrivacySettingsFixture(connections: device.rig.store, host: host)
        let off = PrivacySettingsIntent.privacy(false, host: host, generation: binding.connectionGeneration)
        func rail(at date: Date = .now) -> StationScreenPrivacy {
            StationScreenPrivacy(displayedHost: host, binding: binding, liveBinding: device.owner.binding,
                                 settings: settings.privacySettingsState(now: date))
        }
        #expect(rail().intent == off)
        for count in 1...2 {
            settings.performPrivacySettings(try #require(rail().intent))
            try await waitUntil { @MainActor in try await commands(device).count == count }
            try #require(try await commands(device).last == false, "A retry must never pre-arm the Mac")
            #expect(rail().intent == nil)
            try await device.rig.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
            try await waitUntil { @MainActor in device.rig.store.privacyLocal[host]?.request == nil }
            try await device.refresh()
            let status = settings.privacySettingsState().privacy
            #expect(!status.pending && !status.isPrivate && status.shown == .unconfirmed)
            #expect(status.detail.contains("another device"))
            #expect(rail().label.rawValue == "Retry Privacy Off")
            #expect(rail(at: .now.addingTimeInterval(60)).intent == off)
            #expect(device.rig.store.privacyBlocksCapture(host) && !device.owner.canStart(binding))
            #expect(device.capture.startCount == 0 && !device.owner.isListeningForPrivacyExit)
        }
        #expect(try await commands(device) == [false, false])
        // Releasing the phone sends no broadcast. Only a deliberate retry can settle Off here.
        settings.performPrivacySettings(try #require(rail().intent))
        try await waitUntil { @MainActor in try await commands(device).count == 3 }
        try await device.confirmPrivacy(false)
        #expect(try await commands(device) == [false, false, false])
        #expect(!device.rig.store.privacyBlocksCapture(host) && device.owner.canStart(binding))
        #expect(rail().label == .off)
        await device.close()
    }

    @Test func savedAmbientWaitsForOffAndTheRetryDoesNotSurviveReconnect() async throws {
        let original = try StickyAmbientDevice()
        defer { original.clean() }
        try await original.connect()
        await original.owner.turnOn(for: try original.binding)
        let device = try StickyAmbientDevice(suite: original.suite)
        try await device.connect(privateMode: true)
        let rig = device.rig, host = rig.endpoint.id
        try await rig.store.setPrivacy(on: false, host: host)
        try await rig.socket.push(.duckMode(on: true, reason: "held_elsewhere"))
        try await waitUntil { @MainActor in rig.store.privacyLocal[host]?.request == nil }
        for _ in 0..<3 { try await device.refresh() }
        #expect(device.saved && device.capture.startCount == 0)
        #expect(try await commands(device) == [false])
        #expect(try await audioFrames(rig.socket).isEmpty)
        try await rig.drop()
        try await rig.reconnect(mode: .duckMode(on: false))
        let current = rig.store.privacySwitch(host)
        #expect(current.shown == .confirmedNotPrivate && current.nextRequestOn && !current.heldElsewhere)
        #expect(try await commands(device).isEmpty)
        try await device.refresh()
        #expect(device.owner.isListening && device.capture.startCount == 1)
        await device.close()
        await original.close()
    }

    private func commands(_ device: StickyAmbientDevice) async throws -> [Bool] {
        try await device.rig.socket.sentFrames().compactMap {
            if case .control(.setPrivacy(let on)) = $0.payload { return on }
            return nil
        }
    }
}
#endif
