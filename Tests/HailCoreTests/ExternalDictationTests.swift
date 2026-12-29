#if os(macOS)
import CoreAudio
import Foundation
import HailProtocol
import Testing
@testable import HailCore
@testable import HailTestSupport

extension FakeDictationSource: MacDictationSource {
    func matchingPID(_ object: AudioObjectID) -> pid_t? {
        guard let process = objects[object], process.bundle == "test.dictation" else { return nil }
        return process.pid
    }
    func runningInput(_ object: AudioObjectID) -> Bool { running(object) }
}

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
    @Test func onlySuccessfulListenerRegistrationIsRemoved() {
        typealias Listener = CoreAudioDictationSource.Listener
        var removals: [AudioObjectID] = []
        let remove: Listener.Operation = { object, address, _, _ in
            #expect(address.pointee.mSelector == kAudioProcessPropertyIsRunningInput)
            removals.append(object)
            return noErr
        }
        for status in [kAudioHardwareUnspecifiedError, kAudioHardwareUnspecifiedError, noErr] {
            var token = Listener(7, kAudioProcessPropertyIsRunningInput, {},
                                 add: { _, _, _, _ in status }, remove: remove)
            #expect((token != nil) == (status == noErr))
            #expect(removals.isEmpty)
            token = nil
        }
        #expect(removals == [7])
    }

    @Test func onlyUnmatchedProcessesAllowWiderPollLeeway() throws {
        let source = FakeDictationSource()
        source.objects[1] = .init(pid: 10, bundle: "other", running: true)
        let probe = MacDictationProbe(source: source)
        var recording = false
        probe.start { recording = $0 }
        let refresh = try #require(source.list)
        #expect(source.pollLeeways == [.milliseconds(20)])
        source.objects[2] = .init(pid: 20, bundle: "test.dictation")
        refresh()
        #expect(source.pollLeeways == [.milliseconds(20), .milliseconds(5)])
        #expect(!recording)
        source.objects[2]?.running = true
        source.tick?()
        #expect(recording)
        refresh()
        source.objects[2] = nil
        refresh()
        #expect(!recording)
        #expect(source.pollLeeways == [.milliseconds(20), .milliseconds(5), .milliseconds(20)])
    }

    @Test func inputCallbackBeforePollInstallationCannotPublishAPartialSample() {
        let source = FakeDictationSource()
        source.objects[1] = .init(pid: 42, bundle: "test.dictation", running: true)
        source.notifyOnInputRegistration = true
        let probe = MacDictationProbe(source: source)
        var readings: [Bool] = []
        probe.start { readings.append($0) }
        #expect(readings == [true])
        #expect(source.pollLeeways == [.milliseconds(5)])
    }

    @Test func reusedObjectReplacesBothListenersAndStoppedProbeIgnoresQueuedSamples() throws {
        let source = FakeDictationSource()
        source.objects[1] = .init(pid: 42, bundle: "test.dictation")
        let probe = MacDictationProbe(source: source)
        var readings: [Bool] = []
        probe.start { readings.append($0) }
        let oldInput = try #require(source.inputs[1])
        let oldRunning = try #require(source.runningChanges[1])
        let refresh = try #require(source.list)
        refresh()
        #expect(source.registrations == 1)
        source.objects[1] = .init(pid: 24, bundle: "test.dictation", running: true)
        source.unavailable = [1]
        refresh()
        #expect(source.inputs.isEmpty && source.runningChanges.isEmpty)
        #expect(readings == [false, false, true])
        source.unavailable = []
        refresh()
        #expect(source.registrations == 2)
        let input = try #require(source.inputs[1])
        let running = try #require(source.runningChanges[1])
        source.objects[1]?.running = false
        running()
        #expect(readings.last == false)
        probe.stop()
        readings.removeAll()
        oldInput()
        oldRunning()
        input()
        running()
        #expect(readings.isEmpty && source.inputs.isEmpty && source.runningChanges.isEmpty)
    }

    @Test(arguments: [false, true])
    func silentInputListenerTracksBothEdges(usePoll: Bool) throws {
        let source = FakeDictationSource()
        source.objects[1] = .init(pid: 42, bundle: "test.dictation")
        let probe = MacDictationProbe(source: source)
        var readings: [Bool] = []
        probe.start { readings.append($0) }
        #expect(source.inputs[1] != nil && readings == [false])
        let signal = try #require(usePoll ? source.tick : source.runningChanges[1])
        signal() // An output-only callback while idle must not activate the hold.
        source.objects[1]?.running = true
        signal()
        source.objects[1]?.running = false
        signal()
        #expect(readings == [false, false, true, false])
    }

    @Test(arguments: [false, true])
    func fifthTickFindsNewProcessWithoutListCallback(listUnavailable: Bool) throws {
        let source = FakeDictationSource()
        source.listUnavailable = listUnavailable
        let probe = MacDictationProbe(source: source)
        var recording = false
        probe.start { recording = $0 }
        let tick = try #require(source.tick)
        source.objects[2] = .init(pid: 2, bundle: "test.dictation", running: true)
        for _ in 0..<4 { tick() }
        #expect(!recording && source.inputs.isEmpty)
        tick()
        #expect(source.pollLeeways == [.milliseconds(20), .milliseconds(5)])
        #expect(recording && source.inputs[2] != nil && source.runningChanges[2] != nil)
        source.listUnavailable = false
        source.objects[2] = nil
        for _ in 0..<5 { tick() }
        #expect(!recording && source.list != nil && source.inputs.isEmpty && source.runningChanges.isEmpty)
    }

    @Test func pollingSurvivesFailedSubscriptionsAndStopsCleanly() throws {
        let source = FakeDictationSource()
        source.unavailable = [1]
        source.objects[1] = .init(pid: 42, bundle: "test.dictation")
        var probe: MacDictationProbe? = MacDictationProbe(source: source)
        var readings: [Bool] = []
        probe?.start { readings.append($0) }
        let tick = try #require(source.tick)
        source.objects[1]?.running = true
        tick()
        #expect(readings == [false, true] && source.inputs.isEmpty && source.runningChanges.isEmpty)
        source.unavailable = []
        for _ in 0..<4 { tick() }
        let running = try #require(source.runningChanges[1])
        let input = try #require(source.inputs[1])
        let list = try #require(source.list)
        probe?.stop()
        readings.removeAll()
        for _ in 0..<5 { tick() }
        list()
        input()
        running()
        #expect(readings.isEmpty && source.tick == nil && source.list == nil)
        #expect(source.inputs.isEmpty && source.runningChanges.isEmpty && source.registrations == 1)
        probe?.start { _ in }
        probe = nil
        #expect(source.tick == nil && source.list == nil && source.inputs.isEmpty && source.runningChanges.isEmpty)
    }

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
