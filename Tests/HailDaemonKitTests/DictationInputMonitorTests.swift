#if os(macOS)
import CoreAudio
import Foundation
import Testing
@testable import HailDaemonKit
@testable import HailTestSupport

extension FakeDictationSource: DictationInputSource {
    func monitor() -> DictationInputMonitor {
        objects[1] = Process(pid: 42, bundle: "test.dictation")
        let monitor = DictationInputMonitor(source: self, bundles: ["test.dictation"], ownPID: 99)
        monitor.start()
        return monitor
    }
}

@MainActor
struct DictationInputMonitorTests {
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
        let monitor = DictationInputMonitor(source: source, bundles: ["test.dictation"], ownPID: 99)
        monitor.start()
        let refresh = try #require(source.list)
        #expect(source.pollLeeways == [.milliseconds(20)])
        source.objects[2] = .init(pid: 20, bundle: "test.dictation")
        refresh()
        #expect(source.pollLeeways == [.milliseconds(20), .milliseconds(5)])
        #expect(!monitor.active)
        source.objects[2]?.running = true
        source.tick?()
        #expect(monitor.active)
        refresh()
        source.objects[2] = nil
        refresh()
        #expect(!monitor.active)
        #expect(source.pollLeeways == [.milliseconds(20), .milliseconds(5), .milliseconds(20)])
    }

    @Test(arguments: [false, true])
    func silentInputListenerTracksBothEdges(usePoll: Bool) throws {
        let source = FakeDictationSource()
        let monitor = source.monitor()
        #expect(source.inputs[1] != nil && !monitor.active)
        let signal = try #require(usePoll ? source.tick : source.runningChanges[1])
        signal() // An output-only callback while idle must not activate the hold.
        #expect(!monitor.active)
        source.objects[1]?.running = true
        signal()
        #expect(monitor.active)
        source.objects[1]?.running = false
        signal()
        #expect(!monitor.active)
    }

    @Test(arguments: [false, true])
    func fifthTickFindsNewProcessWithoutListCallback(listUnavailable: Bool) throws {
        let source = FakeDictationSource()
        source.listUnavailable = listUnavailable
        let monitor = DictationInputMonitor(source: source, bundles: ["test.dictation"], ownPID: 99)
        monitor.start()
        monitor.start()
        let tick = try #require(source.tick)
        source.objects[2] = .init(pid: 2, bundle: "test.dictation", running: true)
        for _ in 0..<4 { tick() }
        #expect(!monitor.active && source.inputs.isEmpty)
        tick()
        #expect(source.pollLeeways == [.milliseconds(20), .milliseconds(5)])
        #expect(monitor.active && source.inputs[2] != nil && source.runningChanges[2] != nil)
        source.listUnavailable = false
        source.objects[2] = nil
        for _ in 0..<5 { tick() }
        #expect(!monitor.active && source.list != nil && source.inputs.isEmpty && source.runningChanges.isEmpty)
    }

    @Test func pollingSurvivesFailedSubscriptionsAndStopsCleanly() throws {
        let source = FakeDictationSource()
        source.unavailable = [1]
        var monitor: DictationInputMonitor? = source.monitor()
        let tick = try #require(source.tick)
        source.objects[1]?.running = true
        tick()
        #expect(monitor?.active == true && source.inputs.isEmpty && source.runningChanges.isEmpty)
        source.unavailable = []
        for _ in 0..<4 { tick() }
        let running = try #require(source.runningChanges[1])
        let input = try #require(source.inputs[1])
        let list = try #require(source.list)
        monitor?.stop()
        for _ in 0..<5 { tick() }
        list()
        input()
        running()
        #expect(monitor?.active == false && source.tick == nil && source.list == nil)
        #expect(source.inputs.isEmpty && source.runningChanges.isEmpty && source.registrations == 1)
        monitor?.start()
        monitor = nil
        #expect(source.tick == nil && source.list == nil && source.inputs.isEmpty && source.runningChanges.isEmpty)
    }
}

extension DictationInputMonitorTests {
    @Test func alreadyRecordingOverlapRemovalAndImmediateResume() {
        let source = FakeDictationSource()
        source.objects = [
            1: .init(pid: 1, bundle: "com.superduper.superwhisper", running: true),
            2: .init(pid: 2, bundle: "com.apple.inputmethod.ironwood"),
            3: .init(pid: 3, bundle: "com.superduper.superwhisper.helper", running: true)
        ]
        let monitor = DictationInputMonitor(source: source, bundles: DictationBundles.defaults, ownPID: 9)
        monitor.start()
        monitor.start()
        #expect(monitor.active && source.registrations == 2)
        source.set(true, object: 2)
        source.set(false)
        #expect(monitor.active)
        source.objects[2] = nil
        source.list?()
        #expect(!monitor.active && source.inputs[2] == nil)
        source.set(true)
        #expect(monitor.active)
        source.set(false)
        #expect(!monitor.active)
    }

    @Test func ownProcessAndOwnBundlesNeverMatchEvenWhenListed() {
        let source = FakeDictationSource()
        source.objects = [
            1: .init(pid: 8, bundle: "test.allowed", running: true),
            2: .init(pid: 9, bundle: "test.own", running: true),
            3: .init(pid: 10, bundle: "com.mickdarling.Hail-macOS", running: true)
        ]
        let monitor = DictationInputMonitor(source: source, bundles: Set(source.objects.values.map(\.bundle)),
                                            ownPID: 8, ownBundle: "test.own")
        monitor.start()
        #expect(!monitor.active && source.inputs.isEmpty)
    }

    @Test func replacementRestartStaleCallbacksAndDeinit() {
        let source = FakeDictationSource()
        var monitor: DictationInputMonitor? = source.monitor()
        let old = source.inputs[1], refresh = source.list
        source.objects[1]?.pid = 24
        source.objects[1]?.running = true
        source.list?()
        #expect(source.registrations == 2 && monitor?.active == true)
        monitor?.stop()
        old?()
        refresh?()
        #expect(source.list == nil && source.inputs.isEmpty && monitor?.active == false)
        source.unavailable = [1]
        monitor?.start()
        #expect(monitor?.active == false)
        source.unavailable = []
        source.list?()
        #expect(source.registrations == 3 && monitor?.active == true)
        monitor = nil
        #expect(source.list == nil && source.inputs.isEmpty)
    }

    @Test func hostSettingsAreOptionalAndReplaceTheDefaults() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults: Set<String> = ["com.superduper.superwhisper", "com.apple.inputmethod.ironwood"]
        #expect(DictationBundles.load(directory: directory) == defaults)
        for (json, expected) in [
            (#"{"ambient":{"target":"tmux:demo"}}"#, defaults),
            (#"{"ambient":{"dictationBundleIDs":["test.app","test.app"]}}"#, ["test.app"]),
            (#"{"ambient":{"dictationBundleIDs":[]}}"#, []),
            (#"{"ambient":{"dictationBundleIDs":["bad id"]}}"#, defaults),
            (#"{"ambient":{"dictationBundleIDs":true}}"#, defaults)
        ] {
            try Data(json.utf8).write(to: directory.appendingPathComponent("host.json"))
            #expect(DictationBundles.load(directory: directory) == expected)
        }
    }
}
#endif
