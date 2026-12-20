import HailProtocol

extension AudioInputKind {
    static func forRoute(_ port: DiagnosticRoutePort) -> Self {
        switch port {
        case .usbAudio: .usb
        // CarPlay advertises a duplex carAudio port, not necessarily a usbAudio mic.
        case .headsetMic, .lineIn, .carAudio: .wired
        case .bluetoothHFP: .bluetoothHFP
        case .builtInMic: .builtIn
        default: .other
        }
    }
}

#if os(iOS)
import AVFoundation
import Foundation
import os

@MainActor
public final class AVAudioSessionBackend: AudioSessionBackend {
    private static let log = Logger(subsystem: "com.mickdarling.hailing-station", category: "output-route")
    let session: AVAudioSession
    private let events: AsyncStream<AudioSessionBackendEvent>
    private let continuation: AsyncStream<AudioSessionBackendEvent>.Continuation
    private let observers = NotificationObserverBag()
    private var outputRouteState = AudioOutputRoutePolicy.State()
    private var reconfigureMarker = AudioOutputReconfigureMarker()
    private var isRepairingOutputRoute = false

    public convenience init() {
        self.init(session: .sharedInstance())
    }

    init(session: AVAudioSession) {
        self.session = session
        let pair = AsyncStream<AudioSessionBackendEvent>.makeStream(bufferingPolicy: .bufferingNewest(16))
        events = pair.stream
        continuation = pair.continuation
        observeNotifications()
    }

    deinit {
        continuation.finish()
    }

    public func configure(allowsBluetoothHFP: Bool) async throws {
        // Arm before setCategory: its notification can be delivered synchronously or shortly after it returns.
        reconfigureMarker.arm()
        do {
            try AudioOutputSessionRouting.configure(session, allowsBluetoothHFP: allowsBluetoothHFP)
        } catch {
            reconfigureMarker.cancel()
            throw error
        }
    }

    public func setActive(_ active: Bool) async throws {
        if active {
            try session.setActive(true)
        } else {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    public func availableInputs() async -> [AudioPort] {
        (session.availableInputs ?? []).map(Self.port)
    }

    public func selectInput(id: AudioPort.ID?) async throws {
        let selected = session.availableInputs?.first { $0.uid == id }
        try session.setPreferredInput(selected)
    }

    public func diagnostics(isActive: Bool) async -> AudioSessionDiagnostics {
        let route = session.currentRoute
        return AudioSessionDiagnostics(
            isActive: isActive,
            input: route.inputs.first.map(Self.port),
            outputs: route.outputs.map(Self.port),
            sampleRate: session.sampleRate
        )
    }

    public func eventStream() async -> AsyncStream<AudioSessionBackendEvent> {
        events
    }

    private func observeNotifications() {
        let center = NotificationCenter.default
        observers.add(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self, continuation] notification in
            let snapshot = AudioOutputSessionRouting.snapshot(notification)
            MainActor.assumeIsolated { self?.repairOutputRoute(snapshot) }
            continuation.yield(.routeChanged)
        })
        observers.add(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [continuation] notification in
            continuation.yield(Self.interruptionEvent(notification))
        })
    }

    private func repairOutputRoute(_ snapshot: AudioOutputSessionRouting.Snapshot) {
        guard !isRepairingOutputRoute else { return }
        var route = AudioOutputSessionRouting.route(session, snapshot: snapshot)
        route.appInitiatedReconfigure = reconfigureMarker.attributes(route.reason)
        isRepairingOutputRoute = true
        defer { isRepairingOutputRoute = false }
        let session = session
        AudioOutputRouteDriver.process(route, state: &outputRouteState, observeDecision: { decision in
            Self.logRouteDecision(decision.reason)
        }, perform: { effect in
            try AudioOutputSessionRouting.apply(effect, to: session)
        })
    }

    private static func logRouteDecision(_ reason: AudioOutputRoutePolicy.DecisionReason) {
        // Fixed messages only: no device names, UIDs, or route payloads in field logs (#852).
        switch reason {
        case .repairRequested: break
        case .userChoiceAssumed: log.info("repair not attempted: user choice assumed")
        case .noHardwareEpisode: log.info("repair not attempted: no hardware episode")
        case .keepalive: log.info("repair not attempted: keepalive")
        case .unsupportedCategory: log.info("repair not attempted: unsupported category")
        case .noExternalEvidence: log.info("repair not attempted: no external evidence")
        case .externalOutputActive: log.info("repair not attempted: external output active")
        case .awaitingRoute: log.info("repair not attempted: awaiting route")
        }
    }

    nonisolated private static func interruptionEvent(_ notification: Notification) -> AudioSessionBackendEvent {
        let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        guard rawType == AVAudioSession.InterruptionType.ended.rawValue else {
            return .interruptionBegan
        }
        let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
        return .interruptionEnded(shouldResume: options.contains(.shouldResume))
    }

    private static func port(_ description: AVAudioSessionPortDescription) -> AudioPort {
        AudioPort(
            id: description.uid,
            name: description.portName,
            kind: .forRoute(AudioRoutePorts.port(description.portType))
        )
    }
}

private final class NotificationObserverBag: @unchecked Sendable {
    private var observers: [any NSObjectProtocol] = []

    func add(_ observer: any NSObjectProtocol) {
        observers.append(observer)
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
#endif
