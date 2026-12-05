#if os(macOS)
import AudioToolbox
import AVFAudio
import CoreAudio
import IOKit.audio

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
