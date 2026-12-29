#if os(macOS)
import CoreAudio
import Foundation

@MainActor
protocol MacDictationSource {
    typealias Changed = @MainActor @Sendable () -> Void
    func processes() -> [AudioObjectID]
    func matchingPID(_ object: AudioObjectID) -> pid_t?
    func runningInput(_ object: AudioObjectID) -> Bool
    func observe(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                 _ changed: @escaping Changed) -> AnyObject?
    func poll(every interval: DispatchTimeInterval, leeway: DispatchTimeInterval,
              _ tick: @escaping Changed) -> @MainActor () -> Void
}

@MainActor
struct CoreAudioDictationSource: MacDictationSource {
    private let system = AudioObjectID(kAudioObjectSystemObject)
    // Station-local configuration. The daemon's independently configured filter may be on another Mac.
    private let tools = Set(UserDefaults.standard.stringArray(forKey: "ambient.dictationBundleIDs")
        ?? ["com.superduper.superwhisper"])

    func runningInput(_ object: AudioObjectID) -> Bool {
        var address = Self.address(kAudioProcessPropertyIsRunningInput)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: running))
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    func observe(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                 _ changed: @escaping Changed) -> AnyObject? {
        Listener(object, key, changed)
    }

    func poll(every interval: DispatchTimeInterval, leeway: DispatchTimeInterval,
              _ tick: @escaping Changed) -> @MainActor () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { MainActor.assumeIsolated { tick() } }
        timer.activate()
        return { timer.cancel() }
    }

    func processes() -> [AudioObjectID] {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let stride = MemoryLayout<AudioObjectID>.stride
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              Int(size) >= stride, Int(size).isMultiple(of: stride) else {
            return []
        }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        let status = objects.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &size, base)
        }
        return status == noErr ? Array(objects.prefix(Int(size) / stride)) : []
    }

    func matchingPID(_ object: AudioObjectID) -> pid_t? {
        var address = Self.address(kAudioProcessPropertyBundleID)
        var bundle: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: bundle))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &bundle) == noErr, let bundle else {
            return nil
        }
        guard tools.contains(bundle.takeRetainedValue() as String) else { return nil }

        address = Self.address(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        size = UInt32(MemoryLayout.size(ofValue: pid))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &pid) == noErr else { return nil }
        return pid
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    @MainActor final class Listener {
        typealias Operation = @MainActor (AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>,
                                          DispatchQueue?, @escaping AudioObjectPropertyListenerBlock) -> OSStatus

        private let object: AudioObjectID
        private var property: AudioObjectPropertyAddress
        private let block: AudioObjectPropertyListenerBlock
        private let remove: Operation
        private var registered = false

        init?(_ object: AudioObjectID, _ key: AudioObjectPropertySelector, _ changed: @escaping Changed,
              add: Operation = AudioObjectAddPropertyListenerBlock,
              remove: @escaping Operation = AudioObjectRemovePropertyListenerBlock) {
            self.object = object
            self.remove = remove
            property = CoreAudioDictationSource.address(key)
            block = { _, _ in MainActor.assumeIsolated { changed() } }
            guard add(object, &property, .main, block) == noErr else { return nil }
            registered = true
        }

        isolated deinit {
            guard registered else { return }
            _ = remove(object, &property, .main, block)
        }
    }
}
#endif
