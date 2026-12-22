#if os(macOS)
import CoreAudio
import Foundation

@MainActor
protocol MacDictationSource {
    typealias Changed = @MainActor @Sendable () -> Void
    func processes() -> [AudioObjectID]
    func matches(_ object: AudioObjectID) -> Bool
    func runningInput(_ object: AudioObjectID) -> Bool
    func observe(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                 _ changed: @escaping Changed) -> AnyObject?
    func poll(every interval: DispatchTimeInterval, _ tick: @escaping Changed) -> @MainActor () -> Void
}

@MainActor
struct CoreAudioDictationSource: MacDictationSource {
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let tools: Set<String> = ["com.superduper.superwhisper"]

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

    func poll(every interval: DispatchTimeInterval, _ tick: @escaping Changed) -> @MainActor () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(5))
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

    func matches(_ object: AudioObjectID) -> Bool {
        var address = Self.address(kAudioProcessPropertyBundleID)
        var bundle: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: bundle))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &bundle) == noErr, let bundle else {
            return false
        }
        return tools.contains(bundle.takeRetainedValue() as String)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    @MainActor private final class Listener {
        let object: AudioObjectID
        var property: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock

        init?(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
              _ onChange: @escaping Changed) {
            self.object = object
            property = CoreAudioDictationSource.address(selector)
            block = { _, _ in MainActor.assumeIsolated { onChange() } }
            guard AudioObjectAddPropertyListenerBlock(object, &property, .main, block) == noErr else { return nil }
        }

        isolated deinit {
            AudioObjectRemovePropertyListenerBlock(object, &property, .main, block)
        }
    }
}
#endif
