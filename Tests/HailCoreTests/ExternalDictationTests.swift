#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
final class DictationFixture: ExternalDictationProbe {
    var callback: (@MainActor (Bool) -> Void)?
    var startsActive = false
    let gate = SleepGate()
    let guarder = AmbientReplyEchoGuard()
    private(set) var starts = 0

    func monitor() -> ExternalDictationMonitor {
        ExternalDictationMonitor(probe: self, sleep: { [gate] delay in
            #expect(delay == .milliseconds(200))
            try await gate.sleep(delay)
        }, changeMask: { [guarder] in guarder.setDictating($0) })
    }

    func start(_ changed: @escaping @MainActor (Bool) -> Void) {
        starts += 1
        callback = changed
        if startsActive { changed(true) }
    }

    func stop() { callback = nil }

    func settle(_ monitor: ExternalDictationMonitor) async throws {
        callback?(false)
        try await waitUntil { await self.gate.isWaiting() }
        #expect(monitor.isPaused && guarder.isMasking)
        await gate.fire()
        try await waitUntil { await MainActor.run { !monitor.isPaused } }
    }
}

@MainActor
struct ExternalDictationTests {
    @Test func absentUnreadableOrIdleDoesNotPauseAndDisabledIgnoresStaleCallbacks() throws {
        let probe = DictationFixture()
        let monitor = probe.monitor()
        monitor.setEnabled(false)
        #expect(probe.starts == 0)
        monitor.setEnabled(true) // No reading, as when registration fails.
        monitor.setEnabled(true)
        #expect(probe.starts == 1 && !probe.guarder.isMasking)
        let old = try #require(probe.callback)
        old(false) // Running menu-bar app with no input.
        #expect(!monitor.isPaused)
        old(true)
        #expect(monitor.isPaused && probe.guarder.isMasking)
        monitor.setEnabled(false)
        #expect(!probe.guarder.isMasking && probe.callback == nil)
        monitor.setEnabled(true)
        old(true)
        #expect(!monitor.isPaused && !probe.guarder.isMasking)
    }

    @Test func restartCancelsSettleAndDoesNotClearOtherMasks() async throws {
        let probe = DictationFixture()
        probe.startsActive = true
        let monitor = probe.monitor()
        monitor.setEnabled(true)
        #expect(monitor.isPaused)
        probe.callback?(false)
        try await waitUntil { await probe.gate.isWaiting() }
        probe.callback?(true)
        await probe.gate.fire()
        probe.guarder.setTapCaptureActive(true)
        try await probe.settle(monitor)
        #expect(!monitor.isPaused && probe.guarder.isMasking)
        probe.guarder.setReplyAudible(true)
        probe.callback?(true)
        monitor.setEnabled(false)
        #expect(probe.guarder.isMasking)
    }

    @Test func dictationSkipsActivityAndSendsOnlySilenceOnTheSameStream() async throws {
        let probe = DictationFixture()
        let monitor = probe.monitor()
        let capture = FakeAudioCapture()
        let sent = SentAudio()
        let streamer = AmbientAudioStreamer(capture: probe.guarder.masking(capture), send: { await sent.send($0) })
        monitor.setEnabled(true)
        try streamer.start()
        let original = streamer.streamID
        let activity = probe.guarder.proactiveActivity.epoch
        probe.callback?(true)
        for _ in 0..<5 { try capture.yield(sineBuffer()) }
        try await waitUntil { await sent.payloads.count >= 2 }
        #expect(probe.guarder.proactiveActivity.epoch == activity)
        #expect(await sent.payloads.allSatisfy { $0.bytes.allSatisfy { $0 == 0 } })
        try await probe.settle(monitor)
        #expect(!probe.guarder.isMasking && streamer.streamID == original)
        for _ in 0..<5 { try capture.yield(sineBuffer()) }
        // Check before explicit shutdown. Both stop() and final pump cleanup stop the source.
        #expect(capture.startCount == 1 && capture.stopCount == 0)
        await streamer.stop()
        let frames = await sent.payloads
        #expect(frames.map(\.sequence) == Array(frames.indices))
        #expect(frames.allSatisfy { $0.streamID == original })
        #expect(frames.prefix(4).allSatisfy { $0.bytes.allSatisfy { $0 == 0 } })
        #expect(frames.dropFirst(5).contains { $0.bytes.contains { $0 != 0 } })
        #expect(frames.last?.isFinal == true && !streamer.isStreaming)
    }

    @Test func macEchoPathCannotRestoreDictationAudio() async throws {
        let mac = PrivatePathBCapture()
        let sent = SentAudio()
        let streamer = AmbientAudioStreamer(capture: mac.capture, send: { await sent.send($0) })
        try streamer.start()
        mac.echoGuard.setReplyAudible(true)
        let before = mac.echoGuard.echoPolicy
        mac.echoGuard.setDictating(true)
        #expect(mac.echoGuard.echoPolicy != before)
        for _ in 0..<5 { try mac.feed() }
        // Do not wait for the forwarder. Even queued buffers must stay masked after release.
        mac.echoGuard.setDictating(false)
        await streamer.stop()
        let frames = await sent.payloads
        #expect(!frames.isEmpty && frames.allSatisfy { $0.bytes.allSatisfy { $0 == 0 } })
    }
}
#endif
