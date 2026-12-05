#if os(macOS)
import AudioToolbox
import AVFAudio
import CoreAudio
import Dispatch
import IOKit.audio
import Synchronization

/// The engine can rebind its AUHAL to a new device without changing its stream format or the HAL default.
@MainActor struct MacAmbientEchoOutputUnit {
    private let engine: AVAudioEngine
    private let unit: AudioUnit

    init?(_ engine: AVAudioEngine) {
        guard engine.isRunning, let unit = engine.outputNode.audioUnit else { return nil }
        self.engine = engine
        self.unit = unit
    }

    func currentDevice() -> AudioObjectID? {
        guard engine.isRunning, engine.outputNode.audioUnit == unit else { return nil }
        var device = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &device, &size) == noErr, size == MemoryLayout<AudioObjectID>.size,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    func observe(_ handler: @escaping @Sendable () -> Void) throws -> (@MainActor () -> Void) {
        let property = kAudioOutputUnitProperty_CurrentDevice
        return try AmbientEchoUnitListeners.observe(handler, add: { callback, context in
            AudioUnitAddPropertyListener(unit, property, callback, context)
        }, remove: { callback, context in
            defer { withExtendedLifetime(engine) {} }
            return AudioUnitRemovePropertyListenerWithUserData(unit, property, callback, context)
        })
    }
}

/// Use an opaque value as the C listener context. An in-flight notification can outlive deregistration
/// without dereferencing freed memory or reaching a replacement registration.
enum AmbientEchoUnitListeners {
    typealias Operation = @MainActor (AudioUnitPropertyListenerProc, UnsafeMutableRawPointer?) -> OSStatus

    private final class Snapshot: Sendable {
        let handlers: [Int: @Sendable () -> Void]
        init(_ handlers: [Int: @Sendable () -> Void]) { self.handlers = handlers }
    }

    private static let nextKey = Mutex(1)
    private static let snapshot = Atomic<UInt>(0)
    private static let readers = Atomic<Int>(0)
    private nonisolated static let changed: AudioUnitPropertyListenerProc = { @Sendable context, _, _, _, _ in
        notify(key: Int(bitPattern: context))
    }

    @MainActor static func observe(_ handler: @escaping @Sendable () -> Void, add: Operation,
                                   remove: @escaping Operation) throws -> (@MainActor () -> Void) {
        let key = try nextKey.withLock { next in
            let key = next
            next += 1
            setHandler(handler, for: key)
            if add(changed, UnsafeMutableRawPointer(bitPattern: key)) == noErr { return key }
            setHandler(nil, for: key)
            throw CoachingSafetyError.unsafeOutput
        }
        return {
            nextKey.withLock { _ in
                setHandler(nil, for: key)
                _ = remove(changed, UnsafeMutableRawPointer(bitPattern: key))
            }
        }
    }

    private nonisolated static func notify(key: Int) {
        readers.wrappingAdd(1, ordering: .sequentiallyConsistent)
        defer { readers.wrappingSubtract(1, ordering: .sequentiallyConsistent) }
        let bits = snapshot.load(ordering: .sequentiallyConsistent)
        guard let pointer = UnsafeRawPointer(bitPattern: bits) else { return }
        Unmanaged<Snapshot>.fromOpaque(pointer).takeUnretainedValue().handlers[key]?()
    }

    // A reader announces itself before loading the pointer. In the same atomic order, a writer
    // replaces the pointer before checking for readers, so a zero count makes the old snapshot safe to release.
    private static func setHandler(_ handler: (@Sendable () -> Void)?, for key: Int) {
        let prior = UnsafeRawPointer(bitPattern: snapshot.load(ordering: .relaxed)).map(Unmanaged<Snapshot>.fromOpaque)
        var handlers = prior?.takeUnretainedValue().handlers ?? [:]
        handlers[key] = handler
        let pointer = handlers.isEmpty ? 0 : UInt(bitPattern: Unmanaged.passRetained(Snapshot(handlers)).toOpaque())
        snapshot.store(pointer, ordering: .sequentiallyConsistent)
        retire(prior?.takeRetainedValue())
    }

    private static func retire(_ previous: Snapshot?) {
        guard readers.load(ordering: .sequentiallyConsistent) != 0, let previous else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(1)) { retire(previous) }
    }
}

// A multi-selection, contradictory controls, or a source we cannot identify invalidates the proof.
@MainActor enum MacAmbientEchoDataSources {
    static func qualify(_ terminals: EchoRouteClass, controls: [AudioObjectPropertyAddress],
                        source: (AudioObjectPropertyAddress) -> EchoRouteClass) -> EchoRouteClass {
        var selected: EchoRouteClass?
        for control in controls where control.mSelector == kAudioDevicePropertyDataSource {
            let output = source(control)
            guard output != .unknown, selected == nil || selected == output else { return .unknown }
            selected = output
        }
        switch (terminals, selected) {
        case (_, nil): return terminals
        case (.roomSpeaker, .roomSpeaker): return .roomSpeaker
        case (.verifiedPrivateHeadphones, .verifiedPrivateHeadphones):
            return .verifiedPrivateHeadphones
        default: return .unknown
        }
    }

    static func read(_ device: AudioObjectID, _ control: AudioObjectPropertyAddress) -> EchoRouteClass {
        var control = control
        var selected: UInt32 = 0
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &control, 0, nil, &size) == noErr,
              size == MemoryLayout<UInt32>.size,
              AudioObjectGetPropertyData(device, &control, 0, nil, &size, &selected) == noErr,
              size == MemoryLayout<UInt32>.size else { return .unknown }
        return classify(selected, kind: kind(device, control, selected),
                        builtIn: MacCoachingDeviceReader.live.scalar(device, kAudioDevicePropertyTransportType)
                            == kAudioDeviceTransportTypeBuiltIn)
    }

    static func classify(_ selected: UInt32, kind: UInt32?, builtIn: Bool) -> EchoRouteClass {
        // Built-in devices can expose these output port types directly as their selected item ID.
        switch kind ?? (builtIn ? selected : nil) {
        case UInt32(kIOAudioOutputPortSubTypeHeadphones), kAudioStreamTerminalTypeHeadphones:
            return .verifiedPrivateHeadphones
        case UInt32(kIOAudioOutputPortSubTypeInternalSpeaker), kAudioStreamTerminalTypeSpeaker:
            return .roomSpeaker
        default: return .unknown
        }
    }

    private static func kind(_ device: AudioObjectID, _ control: AudioObjectPropertyAddress,
                             _ selected: UInt32) -> UInt32? {
        var address = control
        address.mSelector = kAudioDevicePropertyDataSourceKindForID
        var item = selected
        var kind: UInt32 = 0
        let width = UInt32(MemoryLayout<UInt32>.size)
        var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
        let status = withUnsafeMutablePointer(to: &item) { input in
            withUnsafeMutablePointer(to: &kind) { output in
                var translation = AudioValueTranslation(mInputData: input, mInputDataSize: width,
                                                       mOutputData: output, mOutputDataSize: width)
                let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &translation)
                return translation.mOutputDataSize == width ? status : kAudioHardwareBadPropertySizeError
            }
        }
        return status == noErr ? kind : nil
    }
}

extension MacAmbientEchoRoute {
    static func qualifyControls(
        channels: () -> UInt32, register: (AudioObjectPropertyAddress) throws -> Void,
        exists: (AudioObjectPropertyAddress) -> Bool, qualify: ([AudioObjectPropertyAddress]) -> EchoRouteClass
    ) throws -> EchoRouteClass {
        // Watch additions and removals before the first enumeration, even with no current jack or selector.
        try register(.init(mSelector: kAudioObjectPropertyControlList, mScope: kAudioObjectPropertyScopeGlobal,
                           mElement: kAudioObjectPropertyElementMain))
        try register(.init(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput,
                           mElement: kAudioObjectPropertyElementMain))
        let count = channels()
        guard (1...32).contains(count) else { return .unknown }
        let controls = routeControls(channels: count, exists: exists)
        for control in controls { try register(control) }
        let output = qualify(controls)
        let current = routeControls(channels: count, exists: exists)
        guard channels() == count, current.elementsEqual(controls, by: { lhs, rhs in
            lhs.mSelector == rhs.mSelector && lhs.mScope == rhs.mScope && lhs.mElement == rhs.mElement
        }) else { return .unknown }
        return output
    }

    static func routeControls(channels: UInt32, exists: (AudioObjectPropertyAddress) -> Bool)
        -> [AudioObjectPropertyAddress] {
        var controls: [AudioObjectPropertyAddress] = []
        for scope in [kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyScopeOutput] {
            for selector in [kAudioDevicePropertyJackIsConnected, kAudioDevicePropertyDataSource] {
                for element in 0...channels {
                    let address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
                    if exists(address) { controls.append(address) }
                }
            }
        }
        return controls
    }
}
#endif
