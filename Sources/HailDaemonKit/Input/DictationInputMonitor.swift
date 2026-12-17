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
    func observeProcesses(_ changed: @escaping Changed) -> AnyObject?
    func observeInput(_ object: AudioObjectID, _ changed: @escaping Changed) -> AnyObject?
}

@MainActor
final class DictationInputMonitor {
    private let source: any DictationInputSource
    private let bundles: Set<String>
    private let ownPID: pid_t
    private var list: AnyObject?
    private var inputs: [AudioObjectID: (pid: pid_t, listener: AnyObject)] = [:]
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
        guard list == nil, !bundles.isEmpty else { return }
        list = source.observeProcesses { [weak self] in self?.refresh() }
        refresh()
    }

    func stop() {
        list = nil
        inputs.removeAll()
        recording.withLock { $0 = false }
    }

    private func refresh() {
        guard list != nil else { return }
        var current: [AudioObjectID: pid_t] = [:]
        for object in source.processes() {
            guard let identity = source.identity(object), identity.pid != ownPID,
                  bundles.contains(identity.bundle) else { continue }
            current[object] = identity.pid
        }
        inputs = inputs.filter { current[$0.key] == $0.value.pid }
        for (object, pid) in current where inputs[object] == nil {
            if let token = source.observeInput(object, { [weak self] in self?.sample() }) {
                inputs[object] = (pid, token)
            }
        }
        sample()
    }

    private func sample() {
        let active = inputs.keys.contains { source.running($0) }
        recording.withLock { $0 = active }
    }
}

/// HAL metadata only. Subscribe before sampling, including when a process is already recording at startup.
@available(macOS 14.2, *)
@MainActor
private struct CoreAudioDictationSource: DictationInputSource {
    private let system = AudioObjectID(kAudioObjectSystemObject)

    func processes() -> [AudioObjectID] {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let stride = MemoryLayout<AudioObjectID>.stride
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0, Int(size).isMultiple(of: stride) else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return Array(objects.prefix(Int(size) / stride))
    }

    func identity(_ object: AudioObjectID) -> (pid: pid_t, bundle: String)? {
        var pid: pid_t = 0
        var bundle: Unmanaged<CFString>?
        guard read(object, kAudioProcessPropertyPID, &pid),
              read(object, kAudioProcessPropertyBundleID, &bundle), let bundle else { return nil }
        return (pid, bundle.takeRetainedValue() as String)
    }

    func running(_ object: AudioObjectID) -> Bool {
        var input: UInt32 = 0
        return read(object, kAudioProcessPropertyIsRunningInput, &input) && input != 0
    }

    private func read<Value>(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                             _ value: inout Value) -> Bool {
        var address = Self.address(key)
        var size = UInt32(MemoryLayout<Value>.size)
        return withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) == noErr
        }
    }

    func observeProcesses(_ changed: @escaping Changed) -> AnyObject? {
        Listener(system, kAudioHardwarePropertyProcessObjectList, changed)
    }

    func observeInput(_ object: AudioObjectID, _ changed: @escaping Changed) -> AnyObject? {
        Listener(object, kAudioProcessPropertyIsRunningInput, changed)
    }

    private static func address(_ key: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: key, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    @MainActor private final class Listener {
        let object: AudioObjectID
        var property: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock

        init?(_ object: AudioObjectID, _ key: AudioObjectPropertySelector, _ changed: @escaping Changed) {
            self.object = object
            property = CoreAudioDictationSource.address(key)
            block = { _, _ in MainActor.assumeIsolated { changed() } }
            guard AudioObjectAddPropertyListenerBlock(object, &property, .main, block) == noErr else { return nil }
        }

        isolated deinit {
            AudioObjectRemovePropertyListenerBlock(object, &property, .main, block)
        }
    }
}
#endif
