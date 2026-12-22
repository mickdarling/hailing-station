#if os(macOS)
import CoreAudio
import Foundation

/// HAL metadata only. Subscribe before sampling, including when a process is already recording at startup.
@available(macOS 14.2, *)
@MainActor
struct CoreAudioDictationSource: DictationInputSource {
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

    func observe(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                 _ changed: @escaping Changed) -> AnyObject? {
        Listener(object, key, changed)
    }

    func poll(every interval: DispatchTimeInterval, _ tick: @escaping Changed) -> @MainActor () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(5))
        timer.setEventHandler { MainActor.assumeIsolated { tick() } }
        timer.activate()
        return { timer.cancel() }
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
