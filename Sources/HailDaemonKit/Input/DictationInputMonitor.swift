#if os(macOS)
import CoreAudio
import Foundation
import Synchronization

/// Read only the optional ambient setting. The launcher already exports HAIL_CONFIG_DIR.
enum DictationBundles {
    static let defaults: Set<String> = ["com.superduper.superwhisper", "com.apple.inputmethod.ironwood"]

    private struct Host: Decodable {
        struct Ambient: Decodable { let dictationBundleIDs: [String]? }
        let ambient: Ambient?
    }

    static func load(directory: URL = PolicyFile.standard().directory) -> Set<String> {
        let url = directory.appendingPathComponent("host.json")
        guard let file = try? FileHandle(forReadingFrom: url) else { return defaults }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 65_537), data.count <= 65_536,
              let host = try? JSONDecoder().decode(Host.self, from: data),
              let ids = host.ambient?.dictationBundleIDs, ids.count <= 64,
              ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255 &&
                  $0.utf8.allSatisfy { byte in
                      (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                          || byte == 45 || byte == 46
                  }
              }) else { return defaults }
        return Set(ids)
    }
}

/// Tokens remove exactly their own registration on release. A stale callback only samples current objects.
@MainActor
protocol DictationInputSource {
    typealias Changed = @MainActor @Sendable () -> Void
    func processes() -> [AudioObjectID]
    func identity(_ object: AudioObjectID) -> (pid: pid_t, bundle: String)?
    func running(_ object: AudioObjectID) -> Bool
    func observe(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                 _ changed: @escaping Changed) -> AnyObject?
    func poll(every interval: DispatchTimeInterval, leeway: DispatchTimeInterval,
              _ tick: @escaping Changed) -> @MainActor () -> Void
}

@MainActor
final class DictationInputMonitor {
    private struct Watch {
        let pid: pid_t
        var input: AnyObject?
        var running: AnyObject?
    }

    private let source: any DictationInputSource
    private let bundles: Set<String>
    private let ownPID: pid_t
    private var cancelPoll: (@MainActor () -> Void)?
    private var ticks = 0
    private var list: AnyObject?
    private var inputs: [AudioObjectID: Watch] = [:]
    private nonisolated let recording = Mutex(false)
    nonisolated var active: Bool { recording.withLock { $0 } }

    static func live(_ bundles: Set<String>) -> DictationInputMonitor? {
        guard #available(macOS 14.2, *), !bundles.isEmpty else { return nil }
        let monitor = DictationInputMonitor(source: CoreAudioDictationSource(), bundles: bundles)
        monitor.start()
        return monitor
    }

    init(source: any DictationInputSource, bundles: Set<String>, ownPID: pid_t = getpid(),
         ownBundle: String? = Bundle.main.bundleIdentifier) {
        self.source = source
        self.ownPID = ownPID
        // The standalone daemon and the station that captures its audio can have different identities.
        self.bundles = bundles.subtracting([ownBundle, "com.mickdarling.Hail-macOS",
                                            "com.hailingstation.haild"].compactMap { $0 })
    }

    func start() {
        guard cancelPoll == nil, !bundles.isEmpty else { return }
        refresh(starting: true)
    }

    func stop() {
        cancelPoll?()
        cancelPoll = nil
        ticks = 0
        list = nil
        inputs.removeAll()
        recording.withLock { $0 = false }
    }

    isolated deinit { stop() }

    private func tick() {
        guard cancelPoll != nil else { return }
        ticks = (ticks + 1) % 5
        if ticks == 0 { refresh() } else { sample() }
    }

    private func refresh(starting: Bool = false) {
        guard starting || cancelPoll != nil else { return }
        let wasEmpty = inputs.isEmpty
        if list == nil {
            let system = AudioObjectID(kAudioObjectSystemObject)
            list = source.observe(system, kAudioHardwarePropertyProcessObjectList) { [weak self] in
                self?.refresh()
            }
        }
        var current: [AudioObjectID: pid_t] = [:]
        for object in source.processes() {
            guard let identity = source.identity(object), identity.pid != ownPID,
                  bundles.contains(identity.bundle) else { continue }
            current[object] = identity.pid
        }
        inputs = inputs.filter { current[$0.key] == $0.value.pid }
        // isRunning can stay true while idle. Both callbacks only prompt a fresh input read.
        let sampleInput: @MainActor @Sendable () -> Void = { [weak self] in self?.sample() }
        for (object, pid) in current {
            var watch = inputs[object] ?? Watch(pid: pid)
            watch.input = watch.input ?? source.observe(object, kAudioProcessPropertyIsRunningInput, sampleInput)
            watch.running = watch.running ?? source.observe(object, kAudioProcessPropertyIsRunning, sampleInput)
            inputs[object] = watch
        }
        // Keep the fifth-tick rescan even if HAL misses a launch. Only relax leeway without matches.
        if starting || wasEmpty != inputs.isEmpty {
            cancelPoll?()
            let leeway = DispatchTimeInterval.milliseconds(inputs.isEmpty ? 20 : 5)
            cancelPoll = source.poll(every: .milliseconds(100), leeway: leeway) { [weak self] in self?.tick() }
        }
        sample(starting: starting)
    }

    private func sample(starting: Bool = false) {
        guard cancelPoll != nil else { return }
        // Sample subscribed processes immediately. Even wholly unobserved matches join the first poll.
        let active = inputs.contains { object, watch in
            (!starting || watch.input != nil || watch.running != nil) && source.running(object)
        }
        recording.withLock { $0 = active }
    }
}
#endif
