import AVFoundation
import Synchronization
#if os(macOS)
import CoreAudio
#endif

/// A qualification belongs to one running graph. Any route notification retires it on the notifying thread.
/// A fresh capture generation must prove its output again.
@MainActor
final class MacAmbientEchoRoute {
    typealias Observe = (@escaping @Sendable () -> Void) throws -> (@MainActor () -> Void)
    typealias Install = (Observe) throws -> Void
    private let candidate: EchoRouteClass
    final class Qualification: Sendable {
        fileprivate init() {}
        private let value = Atomic(false)
        var isValid: Bool { !value.load(ordering: .sequentiallyConsistent) }
        fileprivate nonisolated func mark() { value.store(true, ordering: .sequentiallyConsistent) }
    }
    private let qualification = Qualification()
    private var issued = false
    private var removals: [@MainActor () -> Void] = []
    var output: EchoRouteClass {
        qualification.isValid ? candidate : .unknown
    }

    func takeSpeakerQualification() -> Qualification? {
        guard !issued, output == .roomSpeaker else { return nil }
        issued = true
        return qualification
    }

    convenience init(observers: [Observe], qualify: () -> EchoRouteClass) {
        self.init(observers: observers, qualifyWithObservers: { _ in qualify() })
    }

    init(observers: [Observe], qualifyWithObservers: (@escaping Install) throws -> EchoRouteClass) {
        let invalidate: @Sendable () -> Void = qualification.mark
        var installed: [@MainActor () -> Void] = []
        func install(_ observe: Observe) throws { installed.append(try observe(invalidate)) }
        do {
            for observe in observers { try install(observe) }
            candidate = try qualifyWithObservers(install)
            removals = installed
        } catch {
            candidate = .unknown
            installed.forEach { $0() }
        }
    }

    func stopObserving() {
        qualification.mark()
        removals.forEach { $0() }
        removals.removeAll()
    }

    isolated deinit { stopObserving() }

    static func iPadOutput(isAppOnMac: Bool, activated: Bool, builtInSpeakers: [Bool]) -> EchoRouteClass {
        isAppOnMac && activated && builtInSpeakers == [true] ? .roomSpeaker : .unknown
    }

    static func live(engine: AVAudioEngine) -> MacAmbientEchoRoute {
        let graph = notification(.AVAudioEngineConfigurationChange, object: engine)
        #if os(macOS)
        return native(engine: engine, graph: graph)
        #else
        let session = AVAudioSession.sharedInstance()
        return Self(observers: [
            graph, notification(AVAudioSession.routeChangeNotification, object: session),
            notification(AVAudioSession.interruptionNotification, object: session),
            notification(AVAudioSession.mediaServicesWereResetNotification, object: nil)
        ], qualify: {
            // The ambient capture factory runs after session activation. Require a running graph as well.
            iPadOutput(isAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac, activated: engine.isRunning,
                       builtInSpeakers: session.currentRoute.outputs.map { $0.portType == .builtInSpeaker
                           && !$0.uid.isEmpty })
        })
        #endif
    }

    static func notification(_ name: Notification.Name, object: AnyObject?,
                             center: NotificationCenter = .default) -> Observe {
        { handler in
            let callback = notificationHandler(handler)
            let token = center.addObserver(forName: name, object: object, queue: nil, using: callback)
            return { center.removeObserver(token) }
        }
    }

    private nonisolated static func notificationHandler(_ handler: @escaping @Sendable () -> Void)
        -> @Sendable (Notification) -> Void {
        { _ in handler() }
    }
}

#if os(macOS)
extension MacAmbientEchoRoute {
    struct NativeEvidence: Equatable {
        let device: AudioObjectID
        let uid: String
        let streams: [AudioObjectID]
        let output: EchoRouteClass

        @MainActor static func read(device: AudioObjectID, using reader: MacCoachingDeviceReader) -> NativeEvidence? {
            if let headphones = MacCoachingDeviceEvidence.read(device, using: reader) {
                return Self(device: device, uid: headphones.uid, streams: headphones.streams,
                            output: .verifiedPrivateHeadphones)
            }
            guard device != kAudioObjectUnknown, reader.scalar(device, kAudioDevicePropertyDeviceIsAlive) == 1,
                  reader.scalar(device, kAudioObjectPropertyClass) == kAudioDeviceClassID,
                  reader.scalar(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn,
                  let uid = reader.uid(device), !uid.isEmpty,
                  let streams = reader.outputs(device), !streams.isEmpty, streams.count <= 32,
                  Set(streams).count == streams.count, streams.allSatisfy({ stream in
                      stream != kAudioObjectUnknown && reader.scalar(stream, kAudioStreamPropertyDirection) == 0
                          && reader.scalar(stream, kAudioStreamPropertyTerminalType) == kAudioStreamTerminalTypeSpeaker
                  }), reader.scalar(device, kAudioDevicePropertyDeviceIsAlive) == 1 else { return nil }
            return Self(device: device, uid: uid, streams: streams, output: .roomSpeaker)
        }
    }

    private static func native(engine: AVAudioEngine, graph: @escaping Observe) -> MacAmbientEchoRoute {
        let defaults = MacAmbientEchoPropertyListener.live(object: UInt32(kAudioObjectSystemObject),
                                                            selector: kAudioHardwarePropertyDefaultOutputDevice)
        let readers: [Observe] = [graph, defaults]
        guard let unit = MacAmbientEchoOutputUnit(engine) else {
            return Self(observers: readers, qualify: { .unknown })
        }
        let binding = (unit.currentDevice, unit.observe)
        return nativeQualification(binding: binding, observers: readers, qualify: { device, install in
            let reader = MacCoachingDeviceReader.live
            for property in deviceRegistrations(device) { try install(property) }
            guard let streams = reader.outputs(device), !streams.isEmpty, streams.count <= 32,
                  Set(streams).count == streams.count, !streams.contains(kAudioObjectUnknown) else { return .unknown }
            for stream in streams {
                try install(MacAmbientEchoPropertyListener.live(object: stream,
                            selector: kAudioStreamPropertyDirection))
                try install(MacAmbientEchoPropertyListener.live(object: stream,
                            selector: kAudioStreamPropertyTerminalType))
            }
            return try qualifyControls(channels: { engine.outputNode.outputFormat(forBus: 0).channelCount },
                register: { address in
                    try install(MacAmbientEchoPropertyListener.live(object: device, selector: address.mSelector,
                                scope: address.mScope, element: address.mElement))
                }, exists: { address in
                    var address = address
                    return AudioObjectHasProperty(device, &address)
                }, qualify: { controls in
                    guard let evidence = NativeEvidence.read(device: device, using: reader),
                          evidence.streams == streams else { return .unknown }
                    let terminals = qualifyJacks(evidence.output, controls: controls) { readJack(device, $0) }
                    return MacAmbientEchoDataSources.qualify(terminals, controls: controls) {
                        MacAmbientEchoDataSources.read(device, $0)
                    }
                })
        })
    }

    static func nativeQualification(
        binding: (read: () -> AudioObjectID?, observe: Observe), observers: [Observe],
        qualify: (AudioObjectID, Install) throws -> EchoRouteClass
    ) -> MacAmbientEchoRoute {
        Self(observers: [binding.observe] + observers, qualifyWithObservers: { install in
            guard let device = binding.read() else { return .unknown }
            let output = try qualify(device, install)
            return binding.read() == device ? output : .unknown
        })
    }

    private static func deviceRegistrations(_ device: AudioObjectID) -> [Observe] {
        [kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyClass, kAudioDevicePropertyTransportType,
         kAudioDevicePropertyDeviceUID].map {
            MacAmbientEchoPropertyListener.live(object: device, selector: $0)
        } + [MacAmbientEchoPropertyListener.live(object: device, selector: kAudioDevicePropertyStreams,
                                                 scope: kAudioObjectPropertyScopeOutput)]
    }

    static func qualifyJacks(_ terminals: EchoRouteClass, controls: [AudioObjectPropertyAddress],
                             jack: (AudioObjectPropertyAddress) -> UInt32?) -> EchoRouteClass {
        for control in controls where control.mSelector == kAudioDevicePropertyJackIsConnected {
            switch (terminals, jack(control)) {
            case (.roomSpeaker, 0), (.verifiedPrivateHeadphones, 1): continue
            default: return .unknown
            }
        }
        return terminals
    }

    private static func readJack(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var property = address
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }
}
#endif
