import Foundation
@testable import HailCore
import HailProtocol
import Testing

@MainActor
struct AmbientSpeechHoldTests {
    @Test func sustainedSpeechAndShortContinuationDeferFirstSchedule() throws {
        let rig = IdleRig(), guarder = AmbientReplyEchoGuard()
        let playback = rig.controller
        guarder.follow(playback)
        let activity = guarder.speechActivity, token = UUID()
        let frame = try sineBuffer(frames: 960)
        activity.begin(token)
        activity.observe(frame, capturedAt: playback.idleNow(), capture: token)
        #expect(activity.speechUntil == nil)
        activity.allow(true)
        activity.observe(frame, capturedAt: playback.idleNow(), capture: token)
        #expect(activity.speechUntil == nil)
        rig.advance(by: .milliseconds(20))
        activity.observe(frame, capturedAt: playback.idleNow(), capture: token)
        // Do not yield to the asynchronous onset callback before the first frame arrives.
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 8))
        #expect(playback.holds == [.ownerAmbientSpeech] && rig.player.scheduled.isEmpty)
        rig.advance(by: .milliseconds(600))
        activity.observe(frame, capturedAt: playback.idleNow(), capture: token)
        rig.advance(by: .milliseconds(699))
        #expect(rig.player.scheduled.isEmpty)
        rig.advance(by: .milliseconds(1))
        #expect(rig.player.scheduled.count == 1 && !playback.isCaptureSuppressed)
    }

    @Test func recurringVoiceCannotPostponeTheCeilingOrRestartAnExpiredHold() throws {
        let rig = IdleRig(), guarder = AmbientReplyEchoGuard(), token = UUID()
        let playback = rig.controller
        guarder.follow(playback)
        playback.holdState.maximum = .seconds(25)
        let activity = guarder.speechActivity
        activity.begin(token)
        activity.allow(true)
        let voice = try sineBuffer()
        activity.observe(voice, capturedAt: playback.idleNow(), capture: token)
        playback.ingest(firstAudioText(idleReply(), endpoint: "other"))
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1))
        for _ in 0..<49 {
            rig.advance(by: .milliseconds(500))
            activity.observe(voice, capturedAt: playback.idleNow(), capture: token)
        }
        #expect(rig.player.scheduled.isEmpty && rig.abandoned == 0)
        rig.advance(by: .milliseconds(500))
        #expect(rig.player.scheduled.count == 1 && !playback.isCaptureSuppressed)
        activity.observe(voice, capturedAt: playback.idleNow(), capture: token)
        playback.refreshAmbientHold()
        #expect(!playback.isCaptureSuppressed)
        rig.advance(by: .milliseconds(800))
        activity.observe(voice, capturedAt: playback.idleNow(), capture: token)
        playback.refreshAmbientHold()
        #expect(playback.isCaptureSuppressed && rig.abandoned == 0)
    }

    @Test func silenceAndRetiredCaptureCannotReopenTheGate() throws {
        let activity = AmbientSpeechActivity(), token = UUID(), next = UUID()
        let frame = try sineBuffer()
        activity.allow(true)
        activity.begin(token)
        activity.observe(frame, capturedAt: .now, capture: token)
        #expect(activity.speechUntil != nil)
        activity.begin(next)
        activity.observe(frame, capturedAt: .now, capture: token)
        #expect(activity.speechUntil == nil)
        activity.end(token)
        activity.observe(frame, capturedAt: .now, capture: next)
        #expect(activity.speechUntil != nil)
        activity.allow(false)
        activity.allow(true)
        AmbientReplyEchoGuard.silence(frame)
        activity.observe(frame, capturedAt: .now, capture: next)
        #expect(activity.speechUntil == nil)
    }

    @Test func echoAndTalkAreNotNewAmbientTurns() async throws {
        let guarder = AmbientReplyEchoGuard(), source = FakeAudioCapture()
        let capture = guarder.masking(source)
        guarder.speechActivity.allow(true)
        var iterator = try capture.start().makeAsyncIterator()
        defer { capture.stop() }
        guarder.setReplyAudible(true)
        try source.yield(sineBuffer())
        _ = await iterator.next()
        guarder.setReplyAudible(false)
        guarder.setTapCaptureActive(true)
        try source.yield(sineBuffer())
        _ = await iterator.next()
        #expect(guarder.speechActivity.speechUntil == nil)
    }

    @Test func publicMicHoldsAndPrivacyRetiresTheQueueBeforeRelease() async throws {
        let device = try StickyAmbientDevice(), guarder = AmbientReplyEchoGuard()
        defer { device.clean() }
        let rig = IdleRig(), playback = rig.controller
        let store = device.rig.store, host = device.rig.endpoint.id
        guarder.follow(playback)
        store.wireReplyPlayback(playback)
        try await device.connect()
        let capture = device.capture
        device.rig.controller = AmbientListeningController(
            preferenceDefaults: device.defaults, requestPermission: { true },
            makeStreamer: { send in AmbientAudioStreamer(capture: guarder.masking(capture), send: send) },
            releaseSession: {}, send: { _, _ in })
        store.ambientController = device.owner
        await device.owner.turnOn(for: try device.binding)
        try capture.yield(sineBuffer())
        try await waitUntil { @MainActor in playback.holds.contains(.ownerAmbientSpeech) }
        #expect(store.privacySwitch(host).shown == .confirmedNotPrivate)
        let reply = idleReply()
        playback.ingest(idleAudio(reply, sequence: 0, final: true, byte: 1, endpoint: host))
        playback.ingest(firstAudioText(idleReply(), endpoint: host))
        #expect(rig.player.scheduled.isEmpty && device.owner.isListening)
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !playback.isCaptureSuppressed && !device.owner.isListening }
        #expect(playback.queue.isEmpty && playback.firstAudio.isEmpty)
        rig.advance(by: .seconds(150))
        #expect(rig.player.scheduled.isEmpty && rig.abandoned == 0)
        #expect(store.privacySwitch(host).isPrivate)
        try await device.confirmPrivacy(false)
        playback.ingest(idleAudio(reply, sequence: 0, final: true, byte: 1, endpoint: host))
        #expect(rig.player.scheduled.isEmpty)
        await device.close()
    }

    #if os(macOS)
    @Test func macInputHoldsWithoutAnAmbientStreamAndSettlesOnce() async throws {
        let probe = DictationFixture(), rig = IdleRig()
        let monitor = probe.monitor()
        probe.startsActive = true
        monitor.setEnabled(true)
        probe.guarder.follow(rig.controller)
        rig.controller.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1))
        rig.advance(by: .seconds(40))
        #expect(rig.controller.holds == [.externalDictation] && rig.player.scheduled.isEmpty)
        probe.callback?(false)
        try await waitUntil { await probe.gate.isWaiting() }
        probe.callback?(true)
        try await waitUntil { await !probe.gate.isWaiting() }
        #expect(rig.player.scheduled.isEmpty)
        try await probe.settle(monitor)
        #expect(rig.player.scheduled.count == 1 && !rig.controller.isCaptureSuppressed)
        rig.player.completeReply()
        probe.callback?(true)
        rig.controller.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 2))
        #expect(rig.player.scheduled.count == 1)
        monitor.setEnabled(false)
        #expect(rig.player.scheduled.count == 2 && rig.controller.privateEndpoints.isEmpty)
    }
    #endif
}
