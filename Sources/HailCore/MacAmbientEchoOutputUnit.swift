#if os(macOS)
import AudioToolbox
import AVFAudio
import CoreAudio
import IOKit.audio

/// The engine can rebind its AUHAL to a new device without changing its stream format or the HAL default.
/// The output node is retained while the producer takes read-only timing snapshots.
struct MacAmbientEchoOutputUnit: @unchecked Sendable {
    private let engine: AVAudioEngine
    private let node: AVAudioOutputNode
    private let unit: AudioUnit
    @MainActor init?(_ engine: AVAudioEngine) {
        let node = engine.outputNode
        guard engine.isRunning, let unit = node.audioUnit else { return nil }
        self.engine = engine
        self.node = node
        self.unit = unit
    }

    func currentDevice() -> AudioObjectID? {
        guard engine.isRunning, engine.outputNode === node, node.audioUnit == unit else { return nil }
        var device = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &device, &size) == noErr, size == MemoryLayout<AudioObjectID>.size,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    @MainActor func observe(_ handler: @escaping @Sendable () -> Void) throws -> (@MainActor () -> Void) {
        let property = kAudioOutputUnitProperty_CurrentDevice
        return try AmbientEchoUnitListeners.observe(handler, add: { callback, context in
            AudioUnitAddPropertyListener(unit, property, callback, context)
        }, remove: { callback, context in
            defer { withExtendedLifetime(engine) {} }
            return AudioUnitRemovePropertyListenerWithUserData(unit, property, callback, context)
        })
    }

    struct TimingSource: Sendable {
        let engine: ObjectIdentifier
        let device: @Sendable () -> AudioObjectID?
        let latency: @Sendable () -> TimeInterval
        let outputTime: @Sendable () -> AVAudioTime?
        let mixerTime: @Sendable () -> AVAudioTime?
        let clock: AmbientFrameEchoCapture.Clock

        @MainActor static func live(_ engine: AVAudioEngine) -> Self? {
            guard let output = MacAmbientEchoOutputUnit(engine) else { return nil }
            return Self(engine: ObjectIdentifier(engine), device: output.currentDevice,
                        latency: { output.node.presentationLatency },
                        outputTime: { output.node.lastRenderTime },
                        mixerTime: { output.engine.mainMixerNode.lastRenderTime }, clock: .host())
        }
    }

    static func timingProvider(_ source: TimingSource) -> AmbientLiveEchoCapture.TimingProvider? {
        guard let device = source.device() else { return nil }
        let hardwareLatency = source.latency()
        let isCurrent: @Sendable () -> Bool = {
            source.device() == device && source.latency() == hardwareLatency
        }
        return .init(isCurrent: isCurrent, measure: { route in
            guard isCurrent(), let before = source.outputTime(), let mixed = source.mixerTime(),
                  let after = source.outputTime(),
                  let measurement = Self.measure(mixer: .init(mixed), output: .init(before),
                    confirmedOutput: .init(after), hardwareLatency: hardwareLatency, clock: source.clock),
                  isCurrent(), route.isValid else { return nil }
            return .init(route: route, replyEngine: source.engine,
                         mixerToPlayoutNanoseconds: measurement.delay, uncertaintyNanoseconds: measurement.error,
                         renderAnchor: .init(mixed))
        })
    }

    /// On the direct mixer-to-AUHAL connection, equal sample/rate anchors identify the same render quantum.
    /// Bracket the mixer read with the AUHAL timestamp so a render-cycle race cannot supply a different quantum.
    /// Add the output node's device/stream presentation latency to the AUHAL host time. Budget one hardware
    /// frame for presentation timestamp quantization and two nanoseconds for the converted host anchors.
    nonisolated static func measure(
        mixer: AmbientEchoTapRing.Timing, output: AmbientEchoTapRing.Timing,
        confirmedOutput: AmbientEchoTapRing.Timing, hardwareLatency: TimeInterval, clock: AmbientFrameEchoCapture.Clock
    ) -> (delay: Int64, error: UInt64)? {
        let rate = mixer.sampleRate
        guard output == confirmedOutput, rate == output.sampleRate, rate.isFinite, rate > 0,
              let sample = mixer.sampleTime, sample == output.sampleTime,
              let mixerHost = mixer.hostTime, let outputHost = output.hostTime,
              let mixed = clock.nanoseconds(mixerHost), let played = clock.nanoseconds(outputHost),
              hardwareLatency.isFinite, hardwareLatency > 0, hardwareLatency <= 0.5 else { return nil }
        let gap = played >= mixed ? played - mixed : mixed - played
        guard gap <= 500_000_000 else { return nil }
        let frameTime = (1_000_000_000 / (rate * 0.999)).rounded(.up)
        guard frameTime <= 923_000 else { return nil }
        let transport = played >= mixed ? Int64(gap) : -Int64(gap)
        let delay = transport + Int64((hardwareLatency * 1_000_000_000).rounded())
        guard (0...500_000_000).contains(delay) else { return nil }
        return (delay, UInt64(frameTime) + 2)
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
