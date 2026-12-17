#if os(macOS)
import CoreAudio
import Foundation
import Testing
@testable import HailDaemonKit

/// Inject list changes and input edges synchronously. No real microphone, apps or permissions.
@MainActor
final class FakeDictationSource: DictationInputSource {
    struct Process {
        var pid: pid_t
        var bundle: String
        var running = false
    }

    @MainActor private final class Token {
        let cancel: @MainActor () -> Void
        init(_ cancel: @escaping @MainActor () -> Void) { self.cancel = cancel }
        isolated deinit { cancel() }
    }

    var objects: [AudioObjectID: Process] = [:]
    var list: Changed?
    var inputs: [AudioObjectID: Changed] = [:]
    var registrations = 0
    var unavailable = Set<AudioObjectID>()

    func processes() -> [AudioObjectID] { Array(objects.keys) }
    func identity(_ object: AudioObjectID) -> (pid: pid_t, bundle: String)? {
        objects[object].map { ($0.pid, $0.bundle) }
    }
    func running(_ object: AudioObjectID) -> Bool { objects[object]?.running == true }
    func observeProcesses(_ changed: @escaping Changed) -> AnyObject? {
        list = changed
        return Token { [weak self] in self?.list = nil }
    }
    func observeInput(_ object: AudioObjectID, _ changed: @escaping Changed) -> AnyObject? {
        guard !unavailable.contains(object) else { return nil }
        registrations += 1
        inputs[object] = changed
        return Token { [weak self] in self?.inputs[object] = nil }
    }
    func set(_ active: Bool, object: AudioObjectID = 1) {
        objects[object]?.running = active
        inputs[object]?()
    }
    func monitor() -> DictationInputMonitor {
        objects[1] = Process(pid: 42, bundle: "test.dictation")
        let monitor = DictationInputMonitor(source: self, bundles: ["test.dictation"], ownPID: 99)
        monitor.start()
        return monitor
    }
}

@MainActor
struct DictationInputMonitorTests {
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
