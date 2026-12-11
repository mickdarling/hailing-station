#if os(macOS)
import CoreAudio
import Foundation
public import Observation

/// The probe reports only whether a supported tool is currently using input. No audio, keys or text.
@MainActor
protocol ExternalDictationProbe: AnyObject {
    func start(_ changed: @escaping @MainActor (Bool) -> Void)
    func stop()
}

/// One per station. Only the falling edge waits, so a rapid restart never leaks a syllable between takes.
@MainActor @Observable
public final class ExternalDictationMonitor {
    public private(set) var isPaused = false
    private let probe: any ExternalDictationProbe
    private let changeMask: @MainActor (Bool) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var observation: UUID?

    init(
        probe: any ExternalDictationProbe,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        changeMask: @escaping @MainActor (Bool) -> Void
    ) {
        self.probe = probe
        self.sleep = sleep
        self.changeMask = changeMask
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != (observation != nil) else { return }
        guard enabled else {
            observation = nil
            probe.stop()
            pending?.cancel()
            pending = nil
            apply(false)
            return
        }
        let id = UUID()
        observation = id
        probe.start { [weak self] recording in
            guard let self, observation == id else { return }
            receive(recording)
        }
    }

    private func receive(_ recording: Bool) {
        if recording {
            pending?.cancel()
            pending = nil
            apply(true)
        } else if isPaused, pending == nil {
            pending = Task { [weak self, sleep] in
                try? await sleep(.milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                pending = nil
                apply(false)
            }
        }
    }

    private func apply(_ paused: Bool) {
        guard isPaused != paused else { return }
        changeMask(paused)
        isPaused = paused
    }
}

/// Observe the HAL process list for launches, exits and object replacement. Subscribe before sampling
/// each input flag so both an already-running recording and a transition during setup are covered.
@MainActor
final class MacDictationProbe: ExternalDictationProbe {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let tools: Set<String> = ["com.superduper.superwhisper"]
    private var changed: (@MainActor (Bool) -> Void)?
    private var list: Listener?
    private var inputs: [AudioObjectID: Listener] = [:]

    func start(_ changed: @escaping @MainActor (Bool) -> Void) {
        self.changed = changed
        list = Listener(Self.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.refresh() }
        refresh()
    }

    func stop() {
        changed = nil
        list = nil
        inputs.removeAll()
    }

    private func refresh() {
        guard list != nil else {
            changed?(false)
            return
        }
        let current = Set(Self.processes().filter { Self.matches($0) })
        inputs = inputs.filter { current.contains($0.key) }
        for object in current where inputs[object] == nil {
            inputs[object] = Listener(object, kAudioProcessPropertyIsRunningInput) { [weak self] in
                self?.sample()
            }
        }
        sample()
    }

    private func sample() {
        let recording = inputs.keys.contains { object in
            var address = Self.address(kAudioProcessPropertyIsRunningInput)
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: running))
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running) == noErr && running != 0
        }
        changed?(recording)
    }

    private static func processes() -> [AudioObjectID] {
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

    private static func matches(_ object: AudioObjectID) -> Bool {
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
              onChange: @escaping @MainActor @Sendable () -> Void) {
            self.object = object
            property = MacDictationProbe.address(selector)
            block = { _, _ in MainActor.assumeIsolated { onChange() } }
            guard AudioObjectAddPropertyListenerBlock(object, &property, .main, block) == noErr else { return nil }
        }

        isolated deinit {
            AudioObjectRemovePropertyListenerBlock(object, &property, .main, block)
        }
    }
}
#endif
