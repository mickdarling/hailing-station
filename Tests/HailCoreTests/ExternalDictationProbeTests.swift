#if os(macOS)
import CoreAudio
import Foundation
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

extension ExternalDictationTests {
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
}
#endif
