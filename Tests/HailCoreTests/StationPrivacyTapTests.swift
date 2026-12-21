#if os(macOS)
import AppKit
import HailProtocol
import SwiftUI
import Testing
@testable import HailCore

@MainActor
@Suite(.serialized) struct StationPrivacyTapTests {
    @Test func compactTargetsKeepTheirSpacingAcrossPhoneWidths() {
        for width: CGFloat in [304, 359, 374, 386, 424] {
            let slots = StationRailLayout(width: width, accessibility: false)
            #expect(slots.privacy >= 128 && slots.move >= 44)
            #expect(width - slots.move - slots.privacy - 2 * StationRailLayout.spacing >= 76)
            let stacked = StationRailLayout(width: width, accessibility: true)
            #expect(stacked.privacy == width && stacked.move >= 44)
        }
    }

    @Test func mountedPrivacyPillFitsCompactAndAccessibilitySlots() {
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
            let slots = StationRailLayout(width: 304, accessibility: size.isAccessibilitySize)
            let height: CGFloat = size.isAccessibilitySize ? 132 : 44
            for label in [StationPrivacyLabel.on, .off, .unknown, .waiting, .unavailable, .stop] {
                let button = StationPrivacyButton(label: label, width: slots.privacy, height: height, activate: {})
                    .buttonStyle(.plain).dynamicTypeSize(size)
                let host = NSHostingView(rootView: button)
                #expect(abs(host.fittingSize.width - slots.privacy) < 1)
                #expect(host.fittingSize.height >= 44)
            }
        }
    }

    @Test func firstTapBeforeListeningSurvivesAnOffNoticeButCannotToggleBack() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        device.reopen()
        let rig = device.rig
        try await rig.start(listening: false)
        let binding = try device.binding
        let owner = PrivacySettingsFixture(connections: rig.store, host: binding.hostID)
        func rail(_ date: Date = .now) -> StationScreenPrivacy {
            StationScreenPrivacy(displayedHost: binding.hostID, binding: binding, liveBinding: device.owner.binding,
                                 settings: owner.privacySettingsState(now: date))
        }
        let shown = rail()
        #expect(shown.label == .unknown)
        try await device.confirmPrivacy(false)
        #expect(rail().label == .off && rail().accepts(shown))
        owner.performPrivacySettings(try #require(shown.intent))
        try await waitUntil { @MainActor in rig.store.privacySwitch(binding.hostID).pending }
        #expect(rail().label == .waiting && !rail().accepts(shown))
        #expect(rail(.now.addingTimeInterval(11)).accepts(shown))
        try await device.confirmPrivacy(true)
        #expect(rail().label == .on && !rail().accepts(shown))
        let destination = TalkDestinationID(endpointID: binding.hostID, targetID: binding.targetID)
        let talk = StationTranscriptionView(audioSession: AudioRouteModel(controller: ManagedAudioSession(
            backend: FakeAudioSessionBackend(inputs: [.builtIn]))), destinationID: destination,
            route: StationTalkRoute(store: rig.store, selected: { destination }, reportRemoval: { _ in }))
        #expect(talk.privacyBlocksTalk)
        let recording = RecordingFixture()
        recording.card.destinationID = destination
        recording.card.route = talk.route
        await recording.card.begin()
        #expect(!recording.card.isRecording && recording.capture.startCount == 0)
        await device.owner.turnOn(for: binding)
        #expect(device.capture.startCount == 0)
        await device.close()
    }

    @Test func dockOffersOnlyLocalStopDuringGapAndRemovalRetiresTheVeto() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let rig = device.rig
        let old = try device.binding
        await device.owner.turnOn(for: old)
        try await rig.drop()
        let owner = PrivacySettingsFixture(connections: rig.store, host: old.hostID)
        let gap = StationScreenPrivacy(displayedHost: nil, binding: nil, liveBinding: old,
                                       settings: owner.privacySettingsState(), reconnecting: old)
        #expect(gap.dockEnabled && gap.intent == nil)
        let stop = try #require(gap.localStop)
        #expect(rig.store.stopForUnconfirmedPrivacy(stop))
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(!rig.store.stopForUnconfirmedPrivacy(stop))
        try await rig.reconnect(mode: .duckMode(on: false))
        #expect(rig.store.privacyBlocksCapture(old.hostID))
        await rig.store.remove(old.hostID)
        rig.socket = ScriptedSocket()
        try await rig.start(listening: false, mode: .duckMode(on: false))
        #expect(!rig.store.privacyBlocksCapture(old.hostID))
        await device.close()
    }

    @Test func privacyDuringFinishDiscardsTalkWithANotice() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let binding = try device.binding
        let destination = TalkDestinationID(endpointID: binding.hostID, targetID: binding.targetID)
        let speech = TapLifecycleTranscriber()
        await speech.configure(holdStop: true, stopText: "fixture request")
        let card = TranscriptionLabView(capture: FakeAudioCapture(), playback: PausedReplyRig().controller,
                                        transcriber: speech)
        card.destinationID = destination
        card.route = StationTalkRoute(store: device.rig.store, selected: { destination }, reportRemoval: { _ in })
        card.onFinalized = { _ in Issue.record("Private text reached delivery") }
        await card.begin()
        try #require(card.isRecording && card.recordingDestination != nil)
        let finish = Task { await card.finish() }
        try await waitUntil { await speech.stopping }
        try await device.confirmPrivacy(true)
        await speech.releaseStop()
        await finish.value
        #expect(card.status == "Talk discarded for privacy. Nothing sent.")
        #expect(card.finalText.isEmpty && card.volatileText.isEmpty && card.sent.isEmpty)
        let frames = try await device.rig.socket.sentFrames()
        #expect(!frames.contains { if case .text = $0.payload { true } else { false } })
        await device.close()
    }

    @Test func reconnectTapStopsLocalCaptureWithoutAddressingTheReplacementSocket() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        try await device.connect()
        let rig = device.rig
        let old = try device.binding
        await device.owner.turnOn(for: old)
        try await rig.drop()
        try #require(device.owner.reconnect.isPending)
        rig.store.stopForUnconfirmedPrivacy(old)
        #expect(!device.owner.isListening && device.capture.stopCount > 0)
        #expect(!rig.store.privacySwitch(old.hostID).isPrivate)
        try await waitUntil { @MainActor in !device.owner.isOn }
        try await rig.reconnect(mode: .duckMode(on: false))
        try await device.refresh()
        let current = try device.binding
        #expect(current != old && !device.owner.canStart(current))
        #expect(device.capture.startCount == 1)
        let frames = try await rig.socket.sentFrames()
        #expect(!frames.contains { if case .control(.setPrivacy) = $0.payload { true } else { false } })
        #expect(rig.store.showsPrivacySwitch(old.hostID, listening: false))
        await device.close()
    }
}
#endif
