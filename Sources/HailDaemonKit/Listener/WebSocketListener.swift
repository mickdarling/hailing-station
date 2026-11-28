public import Foundation
import Network
public import HailProtocol

// The listener and its opt-in ambient RightyO wiring (#203) share one peer lifecycle boundary.
// swiftlint:disable file_length

public enum WebSocketListenerError: Error, Sendable, Equatable {
    case invalidArguments
    case invalidBindAddress(String)
    case invalidReply
    case sourceHostMismatch
    case stoppedBeforeReady
    case failed(String)
}

/// Device wording depends only on typed delivery evidence and a configured spoken target name.
struct DialogDeliveryNotice {
    let block: DialogBlock
    let earlierDelivered: Int

    var untouched: Bool { block.effects == .none && earlierDelivered == 0 }

    func message(target: String) -> String {
        let first: String
        switch block.cause {
        case .known(let kind): first = "A \(kind.spokenName) is open on \(target)."
        case .uninspectable: first = "Couldn't check \(target) for a dialog."
        }
        return first + " " + remainder
    }

    private var remainder: String {
        guard earlierDelivered > 0 else {
            switch block.effects {
            case .none:
                return "Nothing was sent."
            case .pasteMayHaveExecuted:
                return "Your words may be in the input box, but nothing was submitted."
            case .enterMayHaveExecuted:
                return "Your words may have gone through; check the Mac before resending."
            }
        }
        let lines = earlierDelivered == 1 ? "1 earlier line" : "\(earlierDelivered) earlier lines"
        switch block.effects {
        case .none: return "\(lines) went through; the rest were not sent."
        case .pasteMayHaveExecuted:
            return "\(lines) went through. The next line may be in the input box; the rest were not submitted."
        case .enterMayHaveExecuted:
            return "\(lines) went through, and the next line may have too; check the Mac before resending."
        }
    }
}

enum PeerAmbientTeardownScope {
    /// Deterministic cleanup barrier for lifecycle tests; absent in production.
    @TaskLocal static var beforeEnd: (@Sendable () async -> Void)?
}

/// Structured lifecycle data only. Frame payloads and transcript text never enter listener logs.
public struct WebSocketListenerEvent: Codable, Sendable, Equatable {
    public var event: String
    public var sessionID: UUID?
    public var endpoint: String?
    public var detail: String?

    public init(event: String, sessionID: UUID? = nil, endpoint: String? = nil, detail: String? = nil) {
        self.event = event
        self.sessionID = sessionID
        self.endpoint = endpoint
        self.detail = detail
    }
}

/// A bounded, exact-address WebSocket boundary around independent peer actors. Protocol negotiation and
/// authorization remain testable without a socket in `HostSession`.
public actor WebSocketListener {
    public static let subprotocolName = "hail.v1"

    private let bindAddress: String
    private let queue: DispatchQueue
    private let networkListener: NWListener
    let host: HailHost
    let authorizer: any HostSessionAuthorizing
    let hostName: String
    /// Opt-in single-terminal bridge (#188): uncorrelated replies may reach the one connection selecting
    /// their target. Off by default; multi-terminal hosts keep owner-only delivery.
    let singleTerminalReplyFallback: Bool
    private let maxConnections: Int
    private let helloTimeout: Duration
    let log: @Sendable (WebSocketListenerEvent) -> Void
    /// The peers and their transports by session connection id, dropped together (#941).
    var peers: [UUID: WebSocketPeer] = [:]
    var transports: [UUID: NWConnection] = [:]
    /// Content-free, bounded request correlation; each ledger belongs to exactly one connection (#923).
    var heardTurns: [UUID: HeardTurnRecords] = [:]
    private var readyWaiters: [CheckedContinuation<UInt16, any Error>] = []
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    var readyResult: Result<UInt16, WebSocketListenerError>?
    private var started = false
    /// `stoppedReplyIDs`: replies stopped on any connection (#309), newest last and bounded. Recorded when the
    /// stop is made, so a stop outlives the device that asked for it. `stopsInFlight` holds each stopping session
    /// until then, so its stop is seen even if its peer ends during the await.
    var stopped = false, stopsInFlight: [UUID: HostSession] = [:]
    let stoppedReplyIDs = ReplyStopLedger()
    nonisolated let replyAudioQueue = ReplyAudioQueue()
    /// Opt-in ambient listening (#203): the sink of the authorizer's `AmbientAudioGate`. Nil by default.
    let ambient: (any AmbientListenerWiring)?
    /// Per target, the connection that most recently sent it admitted input (#370). Host-side only.
    /// `replyHold`: connections whose agent replies are refused while private (#735 S-2c); the ambient router sets it.
    let (lastInput, replyHold) = (LastInputLedger(), PrivateReplyHold())
    /// Sessions' unsolicited updates (#609): off unless `--session-updates`. The quiet switch lasts until restart.
    var sessionUpdates = SessionUpdateQueue()
    let silentUpdateGate = SilentSessionUpdateGate()
    var sessionUpdatesQuiet = false {
        didSet {
            silentUpdateGate.setQuiet(sessionUpdatesQuiet)
            if !sessionUpdatesQuiet { Task.detached { await self.drainSilentSessionUpdates(.holdCleared) } }
        }
    }
    var silentUpdateDrainPending: SilentSessionUpdateDrainReason?
    var taskProgressController: ListenerTaskProgress?
    let taskProgressOwnerLifetime = TaskProgressOwnerLifetime()
    var sessionUpdateTaskIDs: Set<UUID> = []
    var sessionUpdateSending: [UUID: SessionUpdateSending] = [:]
    var sessionUpdateTaskAuthorities: [UUID: TaskProgressPublicationAuthority] = [:]
    var sessionUpdatesDelivering = false, sessionUpdatePrivacyRevision: UInt64 = 0
    let sessionUpdateFence = SessionUpdateFence()

    public init(
        bindAddress: String, port: UInt16, host: HailHost,
        authorizer: any HostSessionAuthorizing = ConnectionProbeAuthorizer(),
        hostName: String = "haild",
        maxConnections: Int = 64,
        helloTimeout: Duration = .seconds(10),
        singleTerminalReplyFallback: Bool = false,
        ambient: (any AmbientListenerWiring)? = nil,
        log: @escaping @Sendable (WebSocketListenerEvent) -> Void = { _ in }
    ) throws {
        let address = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxConnections > 0, helloTimeout > .zero else { throw WebSocketListenerError.invalidArguments }
        guard let parsedAddress = parseBindAddress(address) else {
            throw WebSocketListenerError.invalidBindAddress(bindAddress)
        }
        let queue = DispatchQueue(label: "hail.websocket-listener")
        let webSocket = NWProtocolWebSocket.Options(.version13)
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = PayloadLimits.defaultMaxFrameBytes
        webSocket.setClientRequestHandler(queue) { subprotocols, _ in
            guard subprotocols.contains(Self.subprotocolName) else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: Self.subprotocolName)
        }
        let endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: parsedAddress.host, port: endpointPort)
        parameters.allowLocalEndpointReuse = true

        self.bindAddress = parsedAddress.canonical
        self.queue = queue
        self.networkListener = try NWListener(using: parameters)
        (self.host, self.authorizer) = (host, authorizer)
        (self.hostName, self.singleTerminalReplyFallback) = (hostName, singleTerminalReplyFallback)
        (self.maxConnections, self.helloTimeout) = (maxConnections, helloTimeout)
        (self.log, self.ambient) = (log, ambient)
        replyHold.observeEntries { [weak self] revision in
            Task { await self?.cancelProactiveSessionUpdateAudio(beforePrivacyRevision: revision) }
        }
        ambient?.attach(self)
    }

    /// Resolves only after Network.framework reports `.ready`, returning the actual port (including when
    /// tests request port zero). A failed bind never looks like a running daemon.
    public func start() async throws -> UInt16 {
        if let readyResult { return try readyResult.get() }
        return try await withCheckedThrowingContinuation { continuation in
            readyWaiters.append(continuation)
            guard !started else { return }
            started = true
            networkListener.stateUpdateHandler = { [weak self] state in
                Task { await self?.listenerChanged(state) }
            }
            networkListener.newConnectionHandler = { [weak self] connection in
                Task { await self?.accept(connection) }
            }
            networkListener.start(queue: queue)
        }
    }

    public func waitUntilStopped() async {
        if stopped { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }
}

extension WebSocketListener {
    public func stop(reason: String = "requested") async {
        guard !stopped else { return }
        stopped = true
        silentUpdateGate.close()
        peers.values.forEach { $0.replyTransport.retire() }
        taskProgressOwnerLifetime.close()
        sessionUpdateFence.close()
        await taskProgressController?.stop()
        sessionUpdateFence.close()
        networkListener.cancel()
        let active = Array(peers.values)
        (peers, transports) = ([:], [:])
        heardTurns.values.forEach { $0.close() }
        heardTurns.removeAll()
        for peer in active { await peer.stop(reason: reason) }
        await sessionUpdateFence.joinSpeech()
        await stopAmbient(active)
        if readyResult == nil { finishReady(.failure(.stoppedBeforeReady)) }
        emit(WebSocketListenerEvent(event: "listener_stopped", detail: reason))
        let waiters = stopWaiters
        stopWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func listenerChanged(_ state: NWListener.State) async {
        switch state {
        case .ready:
            guard let port = networkListener.port?.rawValue else {
                finishReady(.failure(.failed("listener ready without a port")))
                return
            }
            emit(WebSocketListenerEvent(event: "listener_ready", endpoint: "\(bindAddress):\(port)"))
            finishReady(.success(port))
        case .waiting(let error):
            emit(WebSocketListenerEvent(event: "listener_waiting", detail: "\(error)"))
        case .failed(let error):
            emit(WebSocketListenerEvent(event: "listener_failed", detail: "\(error)"))
            finishReady(.failure(.failed("\(error)")))
            await stop(reason: "listener failed")
        case .cancelled:
            if !stopped { await stop(reason: "listener cancelled") }
        case .setup:
            break
        @unknown default:
            emit(WebSocketListenerEvent(event: "listener_unknown_state"))
        }
    }

    private func finishReady(_ result: Result<UInt16, WebSocketListenerError>) {
        guard readyResult == nil else { return }
        readyResult = result
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters {
            switch result {
            case .success(let port): waiter.resume(returning: port)
            case .failure(let error): waiter.resume(throwing: error)
            }
        }
    }

    private func makeSession() -> HostSession {
        // Attached before the admission checks, so no suspension separates them from the insertion below (#370).
        var deviceStop: (@Sendable (UUID, Int?) async -> Void)?
        if ambient != nil {
            deviceStop = { [weak self] connection, latency in
                await self?.deviceVoiceStopped(connection: connection, latencyMs: latency)
            }
        }
        return HostSession(host: host, authorizer: authorizer, hostName: hostName,
                                  sessionUpdatesEnabled: sessionUpdates.policy.enabled,
                                  modeSnapshot: { [ambient] in
            ambient?.modeSnapshot(connection: $0) ?? [.duckMode(on: false), .mediaMode(on: false)]
        }, snapshotPrivacyOff: { [weak self] in
            await self?.privacyOffFromSnapshot(connection: $0) ?? .refused
        }, deviceVoiceStop: deviceStop,
        selectionWillChange: { [replyAudioQueue] connection, retiring, target, generation in
            replyAudioQueue.selectionWillChange(connection, retiring: retiring,
                to: .init(target: target, generation: generation))
        })
    }

    private func accept(_ connection: NWConnection) async {
        let session = makeSession()
        await session.attachLastInput(lastInput, recordStoppedReply: { [stoppedReplyIDs] id in
            stoppedReplyIDs.record(id)
        }, replyEvent: { [weak self, log] event in
            log(event)
            if event.event == "session_update_interaction", let connection = event.sessionID {
                Task { await self?.drainSessionUpdates(.interaction, connection: connection) }
            }
        })
        guard !stopped else { return connection.cancel() }
        let id = UUID()
        guard peers.count < maxConnections else {
            connection.cancel()
            emit(WebSocketListenerEvent(
                event: "session_rejected", sessionID: id, endpoint: "\(connection.endpoint)",
                detail: "connection limit reached"
            ))
            return
        }
        let peer = WebSocketPeer(
            id: id, connection: connection, session: session, queue: queue,
            helloTimeout: helloTimeout, log: log
        ) { [weak self] endedID in
            Task { await self?.peerEnded(endedID) }
        }
        (peers[id], transports[session.connectionID]) = (peer, connection)
        replyAudioQueue.register(session.connectionID)
        await peer.start()
    }

    /// No suspension between checking peer membership and the router's off. `peerEnded` removes the peer
    /// before ending it at the gate, so even an off in flight at teardown cannot clear a later park.
    private func privacyOffFromSnapshot(connection: UUID) -> ModeSnapshotPrivacyOff {
        guard !stopped, peers.values.contains(where: { $0.session.connectionID == connection }) else { return .refused }
        return ambient?.privacyOffFromSnapshot(connection: connection) ?? .refused
    }

    private func deviceVoiceStopped(connection: UUID, latencyMs: Int?) async {
        await ambient?.deviceVoiceStopped(connection: connection, latencyMs: latencyMs)
    }

    private func emit(_ event: WebSocketListenerEvent) { log(event) }
}

extension AmbientAudioEvent {
    /// The stream every event names.
    var stream: UUID {
        switch self {
        case .started(let stream, _, _), .segment(let stream, _, _), .ended(let stream, _): stream
        }
    }
}

/// The listener's view of ambient listening (#203): bound once to the listener, told when a connection ends,
/// and drained on shutdown.
public struct TaskProgressAmbientAudience: Sendable, Equatable {
    public let connection: UUID
    public let stream: UUID
    public init(connection: UUID, stream: UUID) { (self.connection, self.stream) = (connection, stream) }
}

public protocol AmbientListenerWiring: AnyObject, Sendable {
    func attach(_ listener: WebSocketListener)
    /// Read-only effective first-start state (#941); never arms the connection or consumes parked state.
    func modeSnapshot(connection: UUID) -> [ControlPayload]
    /// An authorized snapshot-capable device's own off: refused, an armed switch exit, or parks cleared
    /// without an arming and needing an off notice.
    func privacyOffFromSnapshot(connection: UUID) -> ModeSnapshotPrivacyOff
    /// Stops every child serving `connection`; never cancels a run, so an in-flight dispatch finishes typing.
    func stop(connection: UUID)
    /// `stop(connection:)` with the ended peer's Hello claims (#735 meeting mode restore (MM-E)), which a parked
    /// meeting keeps to decide whether its restore records. The default ignores them.
    func stop(connection: UUID, device: AmbientPeerDevice?)
    /// Stops every child, then waits (bounded) until each is reaped and each run returns.
    func shutdown() async
    /// True while `stream` is the most recent stream `connection` started, active or ended, and the connection
    /// has not ended since; false once it is superseded.
    func isLatest(stream: UUID, connection: UUID) -> Bool
    /// Subscribes to admitted device diagnostics, when the wiring uses them (rightyo#124); the default ignores them.
    func observe(_ diagnostics: DiagnosticLog) async
    /// Told of every reply frame this host delivered, so ambient requests repeating one can be dropped (#269).
    func observeReply(_ frame: Frame)
    /// Restarts the active stream's child with the current install (#405); the stream and the phone are untouched.
    func reload() async -> AmbientReloadOutcome
    /// The active stream, if any, and the live children (#405). Never transcript content.
    func status() -> AmbientRouterStatus
    /// The connection whose ambient stream feeds the active child, or nil (#230): the device the user is listening on,
    /// the recipient of last resort for a reply with no request reference. The default has none.
    func activeConnection() -> UUID?
    /// Content-free device report; only the reporting connection's active stream may stop playback.
    func deviceVoiceStopped(connection: UUID, latencyMs: Int?) async
    /// Whether the owner's spoken media mode (#551) is on for `connection`. The default has none.
    func mediaMode(connection: UUID) -> Bool
    /// Synchronous final enqueue gate for proactive updates. Unknown wiring fails closed. No callback may wait
    /// or re-enter the router: only a prepared transport hand-off runs while privacy/media state is locked.
    func withSessionUpdatePermission(connection: UUID, enqueue: @Sendable () -> Bool) -> Bool
    /// Identity-only gate for visual cards. Current audience and enqueue share the routing lock; no audio holds.
    func withSilentSessionUpdateAudience(_ enqueue: @Sendable (UUID?) -> Bool) -> Bool
    func taskProgressAudience() -> TaskProgressAmbientAudience?
    func withTaskProgressPermission(_ audience: TaskProgressAmbientAudience, commit: @Sendable () -> Bool) -> Bool
    /// Identity-only final owner admission. The nonescaping commit changes pure cadence, never I/O or router state.
    func withTaskProgressOwnerPermission(
        _ audience: TaskProgressAmbientAudience, commit: () -> TaskProgressControlResult
    ) -> TaskProgressControlResult
    var sessionUpdatesPrivate: Bool { get }
}

extension AmbientListenerWiring {
    public func observe(_ diagnostics: DiagnosticLog) async {}
    public func stop(connection: UUID, device: AmbientPeerDevice?) { stop(connection: connection) }
}

/// A connection's Hello claims (#735 meeting mode restore (MM-E)): its device name and class. Client claims, never
/// authentication: compared only so a restored meeting never records another device by accident; never logged.
public struct AmbientPeerDevice: Sendable, Equatable {
    public let name: String
    public let deviceClass: String?

    public init(name: String, deviceClass: String?) { (self.name, self.deviceClass) = (name, deviceClass) }

    /// The same claimed device: both known, the same name and the same class, which must be known too (an unknown or
    /// absent class never matches).
    static func matches(_ one: AmbientPeerDevice?, _ other: AmbientPeerDevice?) -> Bool {
        guard let one, let other, one.deviceClass != nil else { return false }
        return one == other
    }
}

extension AmbientListenerWiring {
    public func observeReply(_ frame: Frame) {}
}

extension AmbientListenerWiring {
    public func modeSnapshot(connection: UUID) -> [ControlPayload] {
        [.duckMode(on: false), .mediaMode(on: false)]
    }
    public func privacyOffFromSnapshot(connection: UUID) -> ModeSnapshotPrivacyOff { .refused }

    /// A wiring that cannot reload refuses rather than touching the stream.
    public func reload() async -> AmbientReloadOutcome { .refused("unsupported") }
    public func status() -> AmbientRouterStatus { AmbientRouterStatus() }
    public func activeConnection() -> UUID? { nil }
    public func mediaMode(connection: UUID) -> Bool { false }
    public func withSessionUpdatePermission(connection: UUID, enqueue: @Sendable () -> Bool) -> Bool { false }
    public var sessionUpdatesPrivate: Bool { true }
    public func withSilentSessionUpdateAudience(_ enqueue: @Sendable (UUID?) -> Bool) -> Bool { false }
    public func taskProgressAudience() -> TaskProgressAmbientAudience? { nil }
    public func withTaskProgressPermission(
        _ audience: TaskProgressAmbientAudience, commit: @Sendable () -> Bool
    ) -> Bool { false }
    public func withTaskProgressOwnerPermission(
        _ audience: TaskProgressAmbientAudience, commit: () -> TaskProgressControlResult
    ) -> TaskProgressControlResult { .noTask }
}

/// What `haild ambient reload` did (#405). `refused` carries a content-free rule name.
public enum AmbientReloadOutcome: Sendable, Equatable {
    case reloaded, idle, busy, stopping
    case refused(String)
}

/// The router's view of ambient listening (#405): ids, times and counts only.
public struct AmbientRouterStatus: Sendable, Equatable {
    /// The connection whose stream feeds the active child; nil when idle.
    public var connection: UUID?
    public var target: String?
    /// When the active stream started, and when its current child started (later after a reload).
    public var streamSince: Date?
    public var childSince: Date?
    /// The configured executable's modification time, to tell whether a newer install is not yet running.
    public var installedAt: Date?
    /// Children not yet reaped, including retired ones still finishing.
    public var liveChildren = 0

    public init(connection: UUID? = nil, target: String? = nil, streamSince: Date? = nil, childSince: Date? = nil,
                installedAt: Date? = nil, liveChildren: Int = 0) {
        (self.connection, self.target, self.streamSince) = (connection, target, streamSince)
        (self.childSince, self.installedAt, self.liveChildren) = (childSince, installedAt, liveChildren)
    }
}

extension WebSocketListener {
    /// Internal for lifecycle tests; production calls only from the peer's end callback after finish().
    func peerEnded(_ id: UUID) async {
        guard let peer = peers.removeValue(forKey: id) else { return }
        // Retire input authority before any asynchronous ambient cleanup or environment refresh.
        peer.replyTransport.retire()
        ReplyConnectionStopGate.forget(peer.session.connectionID)
        transports[peer.session.connectionID] = nil
        heardTurns.removeValue(forKey: peer.session.connectionID)?.close()
        // Mark retirement before dropping associations: a pending snapshot must fail closed if it loses them.
        replyAudioQueue.forget(peer.session.connectionID)
        lastInput.forget(connection: peer.session.connectionID)
        await endAmbient(of: peer)
        await refreshTaskProgressEnvironment()
        await drainSilentSessionUpdates(.recipientChanged)
    }

    /// Ends every stream, then waits (bounded) for each ambient child to be reaped and each in-flight dispatch
    /// to finish typing (#203).
    fileprivate func stopAmbient(_ peers: [WebSocketPeer]) async {
        for peer in peers { await endAmbient(of: peer) }
        await ambient?.shutdown()
    }

    /// Ends the peer's ambient stream, if it owns one, and stops its children. Never cancels a run (#203).
    fileprivate func endAmbient(of peer: WebSocketPeer) async {
        if let beforeEnd = PeerAmbientTeardownScope.beforeEnd { await beforeEnd() }
        guard let gate = authorizer.ambientAudio else { return }
        let connection = peer.session.connectionID
        // Read first, so nothing is awaited between the gate's end and the teardown that may park a mode (MM-E).
        let device = AmbientPeerDevice(name: await peer.session.peerName,
                                       deviceClass: await peer.session.peerDeviceKind)
        await gate.end(connection: connection)
        ambient?.stop(connection: connection, device: device)
    }

    /// An ambient request names the `HostSession` connection the gate saw; it is dispatched on behalf of the
    /// listener peer that owns that session, through the same `dispatch(_:)` as `--reply-to`.
    ///
    /// `reference` (#230) is the one `referenceAmbient` minted and wrote into this request's reply block; the
    /// session binds it, host-side, to this connection, its selection generation and the exact target binding
    /// (`HostSession.ambientReplyReference`). Nil dispatches exactly as before.
    ///
    /// `selection` (#636) is the selection generation the stream opened on: the request is delivered only while the
    /// session is still on it, so nothing a stream heard reaches a target after the owner selected another
    /// destination, even after selecting this one again. A stream without one dispatches nothing: the current
    /// selection is never assumed.
    ///
    /// `routedFrom` (#636) is the stream's own target, set only when its consumer addressed one of the owner's voice
    /// routes instead. The route is bound for this dispatch on the stream's `selection`, so the session admits it
    /// only while that exact selection of the stream's target holds. A dispatch that starts under an inherited route
    /// is refused. Every other ambient request, and the local socket's `dispatch` kind, binds none and stays limited
    /// to the selected target.
    func dispatchAmbient(
        _ request: LocalDispatchRequest, reference: UUID? = nil, selection: UUID?, routedFrom: String? = nil
    ) async throws -> UUID? {
        // Never under a route some other delivery bound: a task it spawned inherits the task-local (#636, #688 review).
        guard HostSession.voiceRouted == nil, let selection else { throw LocalDispatchRefusal.notAuthorized }
        guard let peer = peers.first(where: { $0.value.session.connectionID == request.connection }) else {
            throw LocalDispatchRefusal.unknownConnection
        }
        var named = request
        named.connection = peer.key
        // The route is pinned to the selection generation the stream opened on, as the dispatch itself is.
        let routed = routedFrom.map { HostSession.VoiceRouted(from: $0, to: request.target, generation: selection) }
        // The streaming device's own input (#370): a delivered handoff makes it the target's last input device.
        return try await HostSession.$ambientInputDispatch.withValue(true) {
            try await HostSession.$voiceRouted.withValue(routed) {
                guard let reference else { return try await dispatch(named, generation: selection) }
                return try await HostSession.$ambientReplyReference.withValue(reference) {
                    try await dispatch(named, generation: selection)
                }
            }
        }
    }

    /// A voice route's current binding (#636): listed, alive and at the binding its policy entry allows; nil otherwise.
    /// A snapshot for addressing only: local dispatch checks the listing and binding again, and the policy decides.
    func voiceRouteBinding(_ target: String) async -> String? {
        guard let listed = try? await host.registry.listing().first(where: { $0.info.id == target }),
              listed.info.alive, let binding = listed.binding, let policy = await host.refreshedPolicy(),
              policy.targets[target]?.binding == binding else { return nil }
        return binding
    }

    /// #230: for a plain legacy target only (an adapter without contextual delivery, such as `tmux:`), mints a fresh
    /// opaque reply reference and writes it into the prompt's own trailing reply block, so the session can answer
    /// with `haild reply <target> --request <ref>`. A contextual adapter keeps its out-of-band context id and the
    /// original block: the UUID must never enter a bridge's model prompt. A prompt that does not end in the
    /// target's block, or would outgrow the dispatch cap, is left unchanged with no reference.
    func referenceAmbient(_ request: LocalDispatchRequest) async -> (LocalDispatchRequest, UUID?) {
        guard let (adapter, _) = try? await host.registry.resolve(request.target),
              !(adapter is any ProviderContextDelivering) else { return (request, nil) }
        let reference = UUID()
        guard let text = RightyoInputEvent.referencing(request.text, target: request.target, request: reference) else {
            return (request, nil)
        }
        var referenced = request
        referenced.text = text
        return (referenced, reference)
    }

    /// Ambient failed for `stream` (#203): end it at the gate if it is still the active one, so audio stops
    /// being admitted and another device may start, and tell the peer with an `ambient`-prefixed error that
    /// keeps the connection open (the phone stops streaming and releases the microphone on it).
    func ambientFailed(stream: UUID, connection: UUID, message: String) async {
        // The phone applies an `ambient` error to whatever stream it is sending now, so a failure is reported
        // only while no newer stream has started on the connection: an active stream, or one that ended
        // normally and is still dispatching after EOF. A superseded stream's failure is logged by the router.
        let latest: @Sendable (UUID, UUID) -> Bool = { [ambient] stream, connection in
            ambient?.isLatest(stream: stream, connection: connection) ?? false
        }
        guard !stopped, let gate = authorizer.ambientAudio,
              await gate.endForFailure(stream: stream, connection: connection, latest: latest),
              let peer = peers.values.first(where: { $0.session.connectionID == connection }),
              let frame = await peer.session.ambientFailureFrame(message) else { return }
        _ = await peer.send(frame)
    }
}

extension WebSocketListener {
    /// The Hello claims of the peer holding `connection` (MM-E), or nil once it is gone. Compared, never logged.
    func ambientPeerDevice(connection: UUID) async -> AmbientPeerDevice? {
        guard let peer = peers.values.first(where: { $0.session.connectionID == connection }) else { return nil }
        return AmbientPeerDevice(name: await peer.session.peerName, deviceClass: await peer.session.peerDeviceKind)
    }

    /// Whether the connection's device advertised `reply_mute` (#404).
    func acceptsReplyMute(connection: UUID) async -> Bool {
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }) else {
            return false
        }
        return await peer.session.replyMuteFrame(muted: true) != nil
    }

    /// Sends `set_reply_mute` (#404) to the connection's device: `sent`, `unsupported` (it did not advertise
    /// `reply_mute`), `failed` (the send failed) or `no_connection`.
    func setReplyMute(_ muted: Bool, connection: UUID) async -> String {
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }) else {
            return "no_connection"
        }
        guard let frame = await peer.session.replyMuteFrame(muted: muted) else { return "unsupported" }
        return await peer.send(frame) ? "sent" : "failed"
    }

    /// Hold publication across both controls: preserved audio must never start before the device is muted.
    /// A peer without reply mute gets the same cancelling stop as an explicit stop.
    func muteReplyPlayback(connection: UUID) async -> (playback: String, mute: String) {
        guard await acceptsReplyMute(connection: connection) else {
            return (await stopReplyPlayback(connection: connection, markQueuedAudio: true), "unsupported")
        }
        let barrier = ReplyConnectionStopGate.captureControl(connection, cancellingRequests: false)
        defer { ReplyConnectionStopGate.complete(barrier) }
        let playback = await stopReplyPlayback(connection: connection, markQueuedAudio: false,
                                               preservingRequests: true)
        let mute = await setReplyMute(true, connection: connection)
        if mute != "sent" {
            // Never release preserved replies onto a transport whose mute could not be delivered.
            peers.values.first { $0.session.connectionID == connection }?.replyTransport.retire()
        }
        return (playback, mute)
    }

    /// Stops reply playback for the dismissing connection (#309) and returns a fixed outcome token:
    /// `stopped` (sent to the device), `cut` (frames refused only: an older device, or the send failed),
    /// `idle` (nothing mid-stream and no device stop), `coalesced` (a redundant device report), or `no_connection`.
    func stopReplyPlayback(
        connection: UUID, voiceStopAt: ContinuousClock.Instant? = nil, markQueuedAudio: Bool,
        queueStop: ReplyAudioQueue.Stop? = nil, requestStop: ReplyConnectionStopGate.Control? = nil,
        preservingRequests: Bool = false
    ) async -> String {
        precondition(!preservingRequests || (!markQueuedAudio && queueStop == nil && requestStop?.cutoff == nil),
                     "A preserving mute must not accept a request cutoff")
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }) else {
            resolvePlaybackStop(queueStop, control: queueStop?.control ?? requestStop)
            return "no_connection"
        }
        let stop = markQueuedAudio
            ? (queueStop ?? replyAudioQueue.captureStop(connection, orderingControl: true)) : nil
        let control = stop?.control ?? requestStop
            ?? (markQueuedAudio ? nil : ReplyConnectionStopGate.captureControl(
                connection, cancellingRequests: !preservingRequests))
        defer { resolvePlaybackStop(stop, control: control) }
        // The control barrier precedes the session hop; mute preserves request authority.
        let cancellations = markQueuedAudio ? sessionUpdateFence.cancelProactive(connection: connection) : []
        let playbackStop = UUID()
        stopsInFlight[playbackStop] = peer.session
        await ReplyAudioEnqueueTesting.beforeStopSession?()
        let result = await peer.session.stopReplyPlayback(
            voiceStopAt: voiceStopAt, queue: replyAudioQueue, stop: stop, requestCutoff: control?.cutoff,
            preservingRequests: preservingRequests
        )
        for id in result.stopped { stoppedReplyIDs.record(id) }
        stopsInFlight[playbackStop] = nil
        let outcome: String
        if result.coalesced { outcome = "coalesced" } else if let frame = result.frame,
            await sendPlaybackStop(frame, on: peer, control: control) {
            outcome = "stopped"
        } else { outcome = result.stopped.isEmpty ? "idle" : "cut" }
        for receipt in cancellations {
            emit(WebSocketListenerEvent(event: "session_update_speech_cancelled", sessionID: connection,
                detail: "reason=stopped update=\(receipt.update) connection_scoped=true"))
            await peer.cancelSessionUpdate(receipt)
        }
        if let stop {
            await peer.session.markQueuedAudioStopped(replyAudioQueue, stop: stop, targets: result.targets)
        }
        return outcome
    }

    private func resolvePlaybackStop(_ stop: ReplyAudioQueue.Stop?, control: ReplyConnectionStopGate.Control?) {
        ReplyConnectionStopGate.complete(control)
        if let stop { replyAudioQueue.resolve(stop, targets: nil) }
    }

    private func sendPlaybackStop(
        _ frame: Frame, on peer: WebSocketPeer, control: ReplyConnectionStopGate.Control?
    ) async -> Bool {
        guard let prepared = await peer.preparePlaybackStop(frame) else {
            peer.replyTransport.retire()
            return false
        }
        let enqueued = ReplyConnectionStopGate.complete(control) {
            if prepared.enqueue() { return true }
            // A failed control cannot release newer frames onto a transport that did not receive the stop.
            peer.replyTransport.retire()
            return false
        }
        let outcome = enqueued ? await prepared.result() : .refused
        let sent = await peer.replySendSucceeded(outcome)
        await ReplyAudioEnqueueTesting.afterStopSend?()
        return sent
    }
}

extension AmbientAudioGate {
    /// Ends `stream` only if it is still the active one and `connection` owns it, and says whether its failure
    /// is reportable: it was active, or `latest` says no newer stream has started on `connection`. One actor
    /// hop, and starts are announced from this actor, so a newer stream can neither be ended by a stale failure
    /// nor start between the two checks.
    func endForFailure(stream: UUID, connection: UUID, latest: @Sendable (UUID, UUID) -> Bool) -> Bool {
        guard activeStream == stream else { return latest(stream, connection) }
        end(connection: connection)
        return true
    }
}

extension HostSession {
    /// A non-closing error on this negotiated session; nil before negotiation or after close.
    func ambientFailureFrame(_ message: String) -> Frame? {
        guard case .ready(let version) = state else { return nil }
        return response(.error(code: .notAllowed, message: message), version: version)
    }
}

#if os(macOS)
import Synchronization

// Behaviour lives in extensions; only stored state (configuration and `State`) is over the limit (#551).
// swiftlint:disable type_body_length
/// Ambient listening wiring (#203): the sink of the daemon's one `AmbientAudioGate`. A started stream spawns
/// one `RightyoAmbientPipeline` for its connection; segments are handed to the child without blocking; an ended
/// stream closes the child's input and stops it (EOF, then SIGTERM, then SIGKILL). Admitted requests are
/// dispatched in process on behalf of the streaming peer. A run is never cancelled: teardown stops the child,
/// and an in-flight dispatch finishes typing before its run returns. Any failure (a refused start, a run that
/// throws, a child that ends while its stream is open) ends the stream at the gate and sends the peer an
/// `ambient`-prefixed error. Audio and transcripts are never logged.
public final class AmbientRightyoRouter: AmbientAudioSink, AmbientListenerWiring {
    public struct Configuration: Sendable {
        public var executable: URL
        public var config: URL
        public var target: String
        /// Initial startup validation hint only. Stream dispatch uses the admission scope's binding.
        public var binding: String
        /// Admit turns that are not `live-microphone`. Tests only; the daemon leaves it false.
        public var allowSynthetic: Bool
        public var timing: RightyoChildProcess.Timing
        /// How long daemon shutdown waits for runs still dispatching. Past it the daemon exits anyway: a tmux
        /// prompt still being typed may be left partly typed and unsubmitted in the pane (as #204's taint rule
        /// describes for an abandoned send); nothing is retried.
        public var shutdownGrace: TimeInterval
        /// Each ambient dispatch is recorded as `pushed(tool: "ambient-dispatch")`, or `ambient-dispatch-routed` for
        /// a voice route (#636), with the target and byte count, never text, as the `--reply-to` socket records
        /// `local-dispatch`; a failed record refuses the dispatch.
        public var audit: AuditLog?
        /// Acknowledgement clips (rightyo#105): each admitted request plays one on its phone first. Nil is off.
        public var acknowledgements: AmbientAckLibrary?
        /// Reply control (rightyo#124): each child gets `--control-fd`, and `replyPlayback` feeds it. Off by default.
        public var replyControl = false
        /// How long the owner's spoken media mode (#551) lasts before it turns itself off.
        public var mediaTimeout: TimeInterval = AmbientRightyoRouter.defaultMediaTimeout
        /// #735 meeting mode (rightyo#227): the host-only session state's auto-end, three hours by default.
        public var meetingTimeout: TimeInterval = AmbientRightyoRouter.defaultMeetingTimeout
        /// MM-C opens/closes its encrypted record here (#735 meeting mode (rightyo#227)); no record is built yet.
        /// Called in change order, outside the state lock, once per real change. It must return at once.
        public var onMeetingChange: (@Sendable (MeetingChange) -> Void)?
        /// The wall clock that meeting and media expiries are fixed and restored on (MM-E). Tests only change it.
        var now: @Sendable () -> Date = { Date() }
        /// Monotonic duplicate-stop window (#1212); injectable for deterministic boundary tests.
        var voiceStopClock: @Sendable () -> ContinuousClock.Instant = { .now }
        /// Awaited by each acknowledgement and stop confirmation before its clip is sent. Nil in the daemon;
        /// tests hold clips to verify notice ordering (#894) and stop-confirmation retirement (#1212).
        var acknowledgementHold: (@Sendable () async -> Void)?
        /// Called with the connection once a "Nothing was sent." clip is queued on its privacy clip chain. Nil in the
        /// daemon: tests only set it, to change privacy at a known point between queuing and playing (#894 review).
        var notSentQueued: (@Sendable (UUID) -> Void)?
        /// Awaited with the connection once a "Nothing was sent." clip has passed its play-time privacy check, just
        /// before its frames are sent. Nil in the daemon, so nothing waits: tests only set it, to decide privacy inside
        /// that window (#913).
        var notSentPlaying: (@Sendable (UUID) async -> Void)?
        /// Called with the connection once a start has made its child, just before the lock that admits it (#941). Nil
        /// in the daemon: tests only set it, to change privacy between the two (`admitsPrivacy`).
        var childMade: (@Sendable (UUID) -> Void)?
        var clipVoiceEntryRecognized: (@Sendable () -> Void)?
        /// How long an owner's off waits for a restore source's pong before judging it stale (#941). Three seconds:
        /// a live peer's WebSocket stack answers a ping at once (`URLSessionWebSocketTask` does so itself), so this
        /// only absorbs a slow network; the probe runs off every lock and delays nothing else. Tests shorten it.
        var privacyProbeTimeout: Duration = .seconds(3)
        /// Awaited with the off's connection before an owner's off decides its restore sources (#941). Nil in the
        /// daemon: tests only set it, to change a source's privacy before that decision.
        var offScoping: (@Sendable (UUID) async -> Void)?
        /// How long the owner's spoken duck mode (#735) lasts before it turns itself off: host.json
        /// `ambient.duckTimeout`, or `defaultDuckTimeout`.
        public var duckTimeout: TimeInterval = AmbientRightyoRouter.defaultDuckTimeout
        /// How long a child launched start-private (#735 S-2b) has to emit `started` before it is killed.
        public var startDeadline: TimeInterval = RightyoAmbientPipeline.defaultStartDeadline
        var ownerClipHome = FileManager.default.homeDirectoryForCurrentUser
        var gapClock: @Sendable () -> ContinuousClock.Instant = { .now }
        /// Production keeps the fixed notice bound; synthetic tests can control their wait independently.
        var sessionChangeNoticeTimeout: TimeInterval = AmbientRightyoRouter.sessionChangeNoticeDeadline
        /// How long each child has to ack a `{"duck":true}` (#735 S-8). Not configurable: tests only shorten it.
        var ackDeadline: TimeInterval = RightyoAmbientPipeline.ackDeadline
        /// The bound on a privacy entry's announcement (#735 S-8 HS-C), nil for start + ack + margin (round 3: never a
        /// separate constant). Not configurable: tests only shorten it.
        var privacyConfirmTimeout: TimeInterval?
        var privacyBound: TimeInterval {
            privacyConfirmTimeout ?? startDeadline + ackDeadline + AmbientRightyoRouter.privacyConfirmMargin
        }
        /// The owner's allowlisted note destinations (#552); nil leaves spoken notes off.
        public var destinations: VoiceDestinations?
        var notes = VoiceNoteRunner()

        public init(executable: URL, config: URL, target: String, binding: String, allowSynthetic: Bool = false,
                    timing: RightyoChildProcess.Timing = .init(),
                    shutdownGrace: TimeInterval = AmbientRightyoRouter.defaultShutdownGrace, audit: AuditLog? = nil,
                    acknowledgements: AmbientAckLibrary? = nil, replyControl: Bool = false) {
            (self.audit, self.acknowledgements, self.replyControl) = (audit, acknowledgements, replyControl)
            (self.executable, self.config, self.target, self.binding) = (executable, config, target, binding)
            (self.allowSynthetic, self.timing, self.shutdownGrace) = (allowSynthetic, timing, shutdownGrace)
        }
    }

    public static let defaultShutdownGrace: TimeInterval = 20
    /// Unreaped children at once: the active stream plus one still finishing.
    public static let maxLiveChildren = 2
    /// Replies this host delivered recently; an ambient request repeating one is the assistant's echo (#269).
    let spokenReplies = RecentSpokenReplies()
    /// Confirmation clips this host sent (#418); heard back word for word, they are echo however short.
    let hostPhrases = HostPhrases()

    public func observeReply(_ frame: Frame) {
        spokenReplies.observe(frame)
        switch frame.payload {
        case .text(let text):
            guard text.isFinal, let reply = text.reply else { return }
            let asked = text.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
            state.withLock { $0.replyAsked = asked ? reply.id : nil }
        case .audio(let audio):
            guard let reply = audio.reply else { return }
            state.withLock { if $0.replyAsked != reply.id { $0.replyAsked = nil } }
        default: return
        }
    }
    /// Runs at once, including those whose child is reaped but whose dispatch is still typing. A run stuck in a
    /// dispatch therefore blocks new starts only once this many are stuck.
    public static let maxRuns = 4
    /// A fixed safety notice must never retain a run indefinitely behind a stalled acknowledgement.
    static let sessionChangeNoticeDeadline: TimeInterval = 2
    /// A retired child forced out to make room for a new device's stream (#366) gets this long after EOF, then this
    /// long after SIGTERM, before SIGKILL: about a second, then it is reaped.
    public static let forcedStopGrace: TimeInterval = 0.5
    /// Segments of the newest start kept while it makes room: 6.4 s of 100 ms segments; the oldest is dropped.
    public static let maxQueuedSegments = 64

    struct State {
        var listener: WeakListener?
        fileprivate let clipPrivacy = ClipDaemonPrivacy()
        fileprivate var clipReservation: ClipReservation?
        var ownerClip: OwnerClip? { clipReservation?.clip }
        var ownerClipArmed: Bool { clipReservation?.armed == true }
        var clipStreamOpen = false
        var active: Active? {
            willSet { if active?.run != newValue?.run { ownerClip?.discard(.streamChanged) } }
        }
        var runs: [UUID: Run] = [:]
        var shuttingDown = false
        /// A reload is building its child (#405); a second one is refused as busy.
        var reloading = false
        var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// Each live connection's most recent started stream (one entry per connection, dropped when it ends),
        /// so a normally ended stream's late failure is still reported until the connection starts another.
        var latest: [UUID: UUID] = [:]
        /// One timestamp per reporting live connection, removed at teardown; never persisted.
        var deviceVoiceStops: [UUID: ContinuousClock.Instant] = [:]
        var stopConfirmations: [UUID: Set<UUID>] = [:]
        var voiceStopLogs: [UUID: VoiceStopLogWindow] = [:]
        /// Each connection's last child-admitted destination, for bookkeeping only; clips use session selection.
        /// Removed at teardown, like `inputRoutes`. A refused start never writes this snapshot.
        var streamTargets: [UUID: String] = [:]
        var retirements = 0
        /// Events waiting for the worker (#366). While a start is making room every later event queues behind it,
        /// so the gate's order is kept; with nothing queued, events are handled at once on the gate's actor. Kept
        /// small by `enqueue`: only the newest start and what still matters to a live child stay queued.
        var queue: [AmbientAudioEvent] = []
        var working = false
        /// The newest stream the gate started: the only one a queued start may make room or spawn for.
        var newestStart: UUID?
        var newestConnection: UUID?
        /// Gate events are ordered. Each start gets a fresh router identity even when a device reuses its stream ID.
        fileprivate var newestStartID: UInt64 = 0
        fileprivate var restoredStartID: UInt64 = 0
        fileprivate var privatePeriods: [UUID: UUID] = [:]
        /// One admission per event in `queue`, in the same order.
        fileprivate var queuedAdmissions: [AudioAdmission] = []
        var peakQueue = 0
        var worker: Task<Void, Never>?
        /// Each live connection's last input route kind (rightyo#164), for its next child's `RIGHTYO_INPUT_ROUTE`;
        /// one entry per connection the listener holds, dropped in `stop(connection:)`.
        var inputRoutes: [UUID: String] = [:]
        /// Connections whose owner turned media mode on (#551), each with its timeout; dropped (and the timeout
        /// cancelled) when it ends, times out or the connection stops. Every child registered meanwhile is told.
        var media: [UUID: AmbientMediaTimer] = [:]
        /// #735 meeting mode (rightyo#227): the profile, start and guarded timeout; exclusive with media and privacy.
        var meeting: [UUID: AmbientMeetingTimer] = [:] {
            willSet {
                // A renewal removes and reinserts the timer. Compare its new profile with the clip's reservation.
                guard let reservation = clipReservation, let profile = reservation.meetingProfile,
                      let connection = runs[reservation.run]?.connection,
                      let nextProfile = newValue[connection]?.profile, nextProfile != profile else { return }
                clipReservation?.meetingProfileChanged = true
                reservation.clip.discard(.modeChanged)
            }
        }
        /// Connections `stop(connection:)` tore down (#735 meeting mode review rounds 1 and 4), recorded there and
        /// never inferred: a late media or meeting entry from a child of theirs, running or still being made, is
        /// refused. A connection id is never reused, so the mark is never lifted for a live connection; it is only
        /// pruned once no child and no start can still speak for it (`pruneClosed`).
        var closed: Set<UUID> = []
        /// Connections whose owner turned duck mode on (#735), kept like `media`. A connection is never in both.
        var duck: [UUID: AmbientDuckTimer] = [:] {
            willSet { if !newValue.isEmpty { revokeClipPrivacy() } }
        }
        /// #735 meeting mode restore (MM-E): the meeting or media mode a dropped connection left on, daemon-wide and
        /// in RAM only, until the next ambient start restores it or privacy, the owner's off or its expiry ends it.
        var parked: ParkedModes?
        /// Privacy each dropped connection held (#941), keyed by that connection (#961: one entry each, so one
        /// connection's stale verdict never drops another's), daemon-wide and in RAM only: every fresh stream starts
        /// private while any is held, until the owner's own privacy-off clears them all. A stale verdict also
        /// drops the judged source's own park. At most `maxParkedPrivacy`.
        var parks: [UUID: ParkedPrivacy] = [:] {
            willSet { if !newValue.isEmpty { revokeClipPrivacy() } }
        }
        /// A park was evicted at the bound (#961). Every fresh stream starts private while it is set, so an eviction
        /// never opens privacy; only the owner's own privacy-off clears it.
        var parkOverflow = false {
            willSet { if newValue { revokeClipPrivacy() } }
        }
        /// The live connection each restored connection took its privacy from (#941), with that arming: the only one
        /// an owner's off there may end. Dropped with the connection.
        var privacySources: [UUID: PrivacySource] = [:]
        /// Sources an owner's off judged stale (#941), with the arming judged: excluded as a privacy source for other
        /// streams, and parking nothing, while they hold that arming; their own privacy is untouched. Provisional, so
        /// any later sign of life lets them count again. Dropped at teardown or the owner's own action there.
        var staleCleared: [UUID: UUID] = [:]
        /// Arming order of meeting and media modes (MM-E): the latest owner command wins a restore or a move.
        var armings = 0
        /// Privacy entries and the last word per connection (#735 S-8 HS-C round 4, `AmbientPrivacyLedger`), and each
        /// connection's one chain for privacy clips and child refusals, queued under this lock as each is decided, so
        /// their order is the order decided.
        var privacy: [UUID: AmbientPrivacyLedger<RightyoAmbientPipeline>] = [:]
        var privacyClips: [UUID: SerialTaskChain] = [:]
        /// The reply whose final text, the latest this host delivered, ended with a question (rightyo#199); nil
        /// otherwise, and cleared by audio of any other reply (a text-less acknowledgement clip). The phone plays
        /// replies in order and reports one end when its queue drains, so that reply is the one just heard.
        var replyAsked: UUID?
    }
    struct WeakListener { weak var value: WebSocketListener? }

    public let configuration: Configuration
    let state = Mutex(State())
    /// #735 meeting mode (rightyo#227): MM-C's hooks in the order state changed; never a clip (review round 2).
    let meetingChanges = SerialTaskChain()
    /// Lifecycle changes only, never PCM segments or a clock poll. Ordered refreshes read current owner state.
    let taskProgressChanges = SerialTaskChain()
    fileprivate let log: @Sendable (WebSocketListenerEvent) -> Void
    /// Wakes the worker; signals coalesce, the events themselves are in `State.queue`.
    fileprivate let wake: AsyncStream<Void>.Continuation
    /// Media and duck mode state for devices (#612, #735), sent one at a time in the order the modes changed, beside
    /// privacy's reply drop and release. Privacy and media clips wait on their notice's place here (#875, #886), so
    /// every piece must stay non-blocking: a frame is posted (`WebSocketPeer.post`, which queues it and returns), never
    /// a blocking send, and no piece ever awaits a clip chain, or a stalled device or clip would hold every
    /// connection's notices and every clip waiting behind them.
    let mediaNotices = SerialTaskChain()
    /// The origin of the privacy ledgers' clock (#735 S-8 HS-C round 4).
    let privacyEpoch = ContinuousClock.now

    public init(configuration: Configuration, log: @escaping @Sendable (WebSocketListenerEvent) -> Void = { _ in }) {
        (self.configuration, self.log) = (configuration, log)
        let (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        let worker = Task { [weak self] in
            for await _ in wakes { await self?.drainQueue() }
            await self?.drainQueue()
        }
        state.withLock { $0.worker = worker }
    }

    /// The same privacy source selection as restore/admission, read under one lock. Media follows the
    /// latest unexpired arming across held and parked modes, as `carryModes` does; a winning meeting is
    /// deliberately absent from the wire. Privacy wins over every media/meeting candidate.
    public func modeSnapshot(connection: UUID) -> [ControlPayload] {
        state.withLock { state in
            let privateStart = state.duck[connection] != nil || Self.privacySource(except: connection, in: state) != nil
            let now = configuration.now()
            var expiry: Date?
            if !privateStart {
                if let media = state.media[connection], media.expiresAt > now {
                    expiry = media.expiresAt
                } else if state.meeting[connection] == nil {
                    var candidates: [(armed: Int, mediaExpiry: Date?)] = []
                    if let park = state.parked, park.expiresAt > now {
                        candidates.append((park.armed, park.media?.expiresAt))
                    }
                    candidates += state.meeting.filter { $0.value.expiresAt > now && state.duck[$0.key] == nil }
                        .map { ($0.value.armed, nil) }
                    candidates += state.media.filter { $0.value.expiresAt > now && state.duck[$0.key] == nil }
                        .map { ($0.value.armed, $0.value.expiresAt) }
                    expiry = candidates.max { $0.armed < $1.armed }?.mediaExpiry
                }
            }
            return [.duckMode(on: privateStart),
                    .mediaMode(on: expiry != nil, expires: expiry.map { Int64($0.timeIntervalSince1970 * 1_000) })]
        }
    }

    /// The snapshot never armed this connection, but its owner's switch off still clears every park and
    /// overflow through the existing owner-off path. A stopping or closed router refuses, as pre-arm does.
    public func privacyOffFromSnapshot(connection: UUID) -> ModeSnapshotPrivacyOff {
        state.withLock { state in
            guard !state.shuttingDown, state.listener?.value != nil, !state.closed.contains(connection) else {
                return .refused
            }
            // An armed connection keeps the existing gate/switch exit, including its clips and notice.
            if state.duck[connection] != nil { return .armed }
            state.endPrivatePeriod(connection)
            ownerOff(connection, reason: "device", in: &state)
            let stillPrivate = state.duck[connection] != nil
                || Self.privacySource(except: connection, in: state) != nil
            return .cleared(stillPrivate: stillPrivate)
        }
    }

    public func attach(_ listener: WebSocketListener) {
        state.withLock { $0.listener = WeakListener(value: listener) }
    }

    /// Called after the state lock is released. Even a delayed callback re-reads current admission; it cannot
    /// resurrect an old stream, owner or task. Public starts do not depend on reply diagnostics being enabled.
    func taskProgressOwnerChanged() {
        guard let listener = state.withLock({ $0.listener?.value }) else { return }
        taskProgressChanges.enqueue {
            await listener.refreshTaskProgressEnvironment()
            await listener.drainSilentSessionUpdates(.recipientChanged)
        }
    }

    /// Called in order from the gate's actor; only spawns, enqueues or signals, never awaits. A start that finds
    /// every child slot taken goes to the worker, which forces the oldest retired child out first (#366); until it
    /// is done, every later event queues behind it. A rare late start after a closed mark is pruned can re-add
    /// `latest` (and a child-admitted target). The gate's bounded ended-connection ring is the real backstop;
    /// the gate never starts streams for torn-down peers while their ids remain in that ring.
    public func ambientAudio(_ event: AmbientAudioEvent) {
        let inline = state.withLock { state -> AdmittedAudio? in
            if case .started(let stream, let connection, _) = event {
                state.ownerClip?.discard(.streamChanged)
                state.clipStreamOpen = true
                state.latest[connection] = stream
                (state.newestStart, state.newestConnection) = (stream, connection)
                state.newestStartID += 1
            }
            // The gate emits each start, its segments and its end in order on one actor.
            guard event.stream == state.newestStart else { return nil }
            if case .ended(let stream, let reason) = event {
                state.ownerClip?.discard(.streamChanged)
                state.clipStreamOpen = false
                // Revoke before queueing so a held notice cannot outlive a refusal or teardown.
                if reason != .final && reason != .idle { state.revoke(stream: stream) }
            } else {
                guard let owner = state.newestConnection else { return nil }
                reapplyOnLife(owner, in: &state)
            }
            let privacy = state.privateAdmission(event)
            // Only a confirmed-public child at admission can tag a segment, including when the handoff queues.
            let permission = state.segmentClipPermission(event, privateAdmission: privacy)
            let admission = AudioAdmission(startID: state.newestStartID, privacy: privacy, clipPermission: permission)
            let admitted = (event: event, admission: admission)
            // Shutting down: nothing more is queued (starts are refused inline as stopping).
            if state.shuttingDown { return admitted }
            // While a reload builds its child (#405), events queue too: the worker waits for the reload, so a start
            // cannot launch beside the reload's child and the old one, past `maxLiveChildren`.
            guard state.queue.isEmpty, !state.working, !state.reloading, !mustMakeRoom(for: event, state) else {
                Self.enqueue(admitted, into: &state)
                return nil
            }
            return admitted
        }
        if let inline { return handle(inline) }
        wake.yield()
        if case .started = event { taskProgressOwnerChanged() }
    }

    /// With reply control on, every admitted diagnostic batch passes through `replyPlayback` (rightyo#124).
    public func observe(_ diagnostics: DiagnosticLog) async {
        guard configuration.replyControl else { return }
        await diagnostics.observe { [weak self] events, connection in
            self?.replyPlayback(events, connection: connection)
        }
    }

    /// The phone's own playback reports for `connection` (rightyo#124), from its admitted diagnostics: the last
    /// `reply_playback_start` or `_end` among them goes to that connection's active stream, if reply control is on.
    /// Never awaits; a full or closed control pipe drops the report.
    public func replyPlayback(_ events: [DiagnosticEvent], connection: UUID) {
        guard configuration.replyControl,
              let phase = events.reversed().lazy.compactMap({ event -> RightyoReplyPhase? in
                  switch event.name {
                  case .replyPlaybackStart: .started
                  case .replyPlaybackEnd, .replyPlaybackError: .ended
                  default: nil
                  }
              }).first else { return }
        let target = state.withLock { state -> (RightyoAmbientPipeline, Bool)? in
            guard let stream = state.latest[connection], let active = state.active, active.stream == stream else {
                return nil
            }
            return (active.pipeline, state.replyAsked != nil)
        }
        guard let (pipeline, replyAsked) = target else { return }
        // Only an end says whether the reply asked the owner something; RightyO times answers from it.
        let asked = phase == .ended && replyAsked
        emit("ambient_reply",
             detail: "phase=\(phase.rawValue) asked=\(asked) reported=\(pipeline.reportReply(phase, asked: asked))")
        if phase == .ended, !asked {
            let listener = state.withLock { $0.listener?.value }
            Task { await listener?.drainSessionUpdates(.naturalPause, connection: connection) }
        }
    }

    /// Same playback stop as a RightyO dismissal; no withdrawal, mode change, or spoken confirmation.
    public func deviceVoiceStopped(connection: UUID, latencyMs: Int?) async {
        var queueStop: ReplyAudioQueue.Stop?
        let reason = state.withLock { state -> String? in
            if state.duck[connection] != nil { return "private" }
            guard !state.shuttingDown, !state.reloading, !state.closed.contains(connection),
                  let active = state.active, state.latest[connection] == active.stream,
                  state.runs[active.run]?.connection == connection,
                  Self.ambientOwner(stream: active.stream, connection: connection,
                                    newestStart: state.newestStart, queued: state.queue) == connection else {
                return "no_active_stream"
            }
            let now = configuration.voiceStopClock()
            // Queue handoffs cannot acquire this router lock; transport completion runs outside that stack.
            queueStop = state.listener?.value?.replyAudioQueue.captureStop(connection, orderingControl: true)
            state.deviceVoiceStops[connection] = now
            // Retire all pending clips, even if their async work resumes later.
            state.stopConfirmations[connection] = nil
            return nil
        }
        if let reason {
            await logVoiceStopIgnore(reason, connection: connection)
            return
        }
        let listener = state.withLock { $0.listener?.value }
        let playback = await listener?.stopReplyPlayback(
            connection: connection, voiceStopAt: configuration.voiceStopClock(), markQueuedAudio: true,
            queueStop: queueStop
        ) ?? "no_connection"
        if playback == "coalesced" {
            await logVoiceStopIgnore("coalesced", connection: connection)
            return
        }
        let latency = latencyMs.map { " latency_ms=\($0)" } ?? ""
        emit("ambient_dismissed", detail: "reason=device-voice-stop scope=playback source=device"
             + " withdrawn=0 delivered=0 playback=\(playback)" + latency)
        // Device playback diagnostics already report the actual end to RightyO; do not synthesize another end.
    }

    public func stop(connection: UUID) { stop(connection: connection, device: nil) }

    /// Teardown parks a meeting or media mode still on (MM-E), or privacy (#941), before removing it, for next start
    /// to restore.
    public func stop(connection: UUID, device: AmbientPeerDevice?) {
        let streams = state.withLock { state -> [UUID] in
            (state.latest[connection], state.inputRoutes[connection], state.streamTargets[connection]) = (nil, nil, nil)
            state.deviceVoiceStops[connection] = nil
            state.stopConfirmations[connection] = nil
            state.voiceStopLogs[connection] = nil
            park(connection: connection, device: device, in: &state)
            state.media.removeValue(forKey: connection)?.timer.cancel()
            endMeeting(connection: connection, reason: "connection", in: &state)
            state.privatePeriods[connection] = nil
            if state.newestConnection == connection { state.newestConnection = nil }
            state.duck.removeValue(forKey: connection)?.timer?.cancel()
            if state.privacy[connection]?.entries.isEmpty != false { state.privacy[connection] = nil }
            // Clips already queued still play in order; a later one (none should come) starts a fresh chain.
            (state.privacyClips[connection], state.privacySources[connection]) = (nil, nil)
            state.staleCleared[connection] = nil
            state.listener?.value?.replyHold.set(false, connection: connection)
            if let active = state.active, state.runs[active.run]?.connection == connection { state.active = nil }
            let streams = state.runs.filter { $0.value.connection == connection }.map(\.key)
            // A retiring child, or one a start is still making, may yet say a mode command; it is refused, never
            // outliving the connection (#735 review round 4). Pruned at once when neither can exist.
            state.closed.insert(connection)
            Self.pruneClosed(in: &state)
            return streams
        }
        for id in streams {
            state.withLock { $0.runs[id]?.sessionChange }?.finish()
            retire(id)
        }
        taskProgressOwnerChanged()
    }

    public func shutdown() async {
        // Queued events are still handled (starts are refused now), and a forced stop in progress finishes.
        let worker = state.withLock { state in
            state.ownerClip?.discard(.streamChanged)
            state.shuttingDown = true
            return state.worker
        }
        wake.finish()
        await worker?.value
        let pipelines = state.withLock { state in
            state.active = nil
            state.latest = [:]
            state.newestConnection = nil
            state.streamTargets = [:]
            for run in state.runs.values { run.sessionChange?.finish() }
            return state.runs.values.map(\.pipeline)
        }
        taskProgressOwnerChanged()
        await withTaskGroup(of: Void.self) { group in
            for pipeline in pipelines { group.addTask { await pipeline.stop() } }
        }
        if await !drain(within: configuration.shutdownGrace) {
            emit("ambient_shutdown_timeout", detail: "runs=\(liveRuns)")
        }
    }

    public func isLatest(stream: UUID, connection: UUID) -> Bool {
        state.withLock { $0.latest[connection] == stream }
    }

    /// Runs not yet returned (tests).
    var liveRuns: Int { state.withLock { $0.runs.count } }
    /// The stream whose child is fed audio now, and the most events ever queued at once (tests).
    var activeStream: UUID? { state.withLock { $0.active?.stream } }
    var activePipeline: RightyoAmbientPipeline? { state.withLock { $0.active?.pipeline } }
    public func activeConnection() -> UUID? {
        state.withLock { state in
            let connection = state.active.flatMap { state.runs[$0.run]?.connection }
            return Self.ambientOwner(stream: state.active?.stream, connection: connection,
                                     newestStart: state.newestStart, queued: state.queue)
        }
    }

    public func withSilentSessionUpdateAudience(_ enqueue: @Sendable (UUID?) -> Bool) -> Bool {
        state.withLock { state in
            guard !state.shuttingDown else { return false }
            let connection = state.active.flatMap { state.runs[$0.run]?.connection }
            let listening = Self.ambientOwner(stream: state.active?.stream, connection: connection,
                                             newestStart: state.newestStart, queued: state.queue)
            return enqueue(listening)
        }
    }

    public func taskProgressAudience() -> TaskProgressAmbientAudience? {
        state.withLock { Self.taskProgressAudience(in: $0) }
    }

    public func withTaskProgressPermission(
        _ audience: TaskProgressAmbientAudience, commit: @Sendable () -> Bool
    ) -> Bool {
        state.withLock { state in
            guard Self.taskProgressAudience(in: state) == audience, !state.shuttingDown,
                  !state.closed.contains(audience.connection), state.duck.isEmpty,
                  state.parks.isEmpty, !state.parkOverflow,
                  state.media[audience.connection] == nil else { return false }
            return commit()
        }
    }

    public func withTaskProgressOwnerPermission(
        _ audience: TaskProgressAmbientAudience, commit: () -> TaskProgressControlResult
    ) -> TaskProgressControlResult {
        state.withLock { state in
            guard Self.taskProgressAudience(in: state) == audience, !state.shuttingDown,
                  !state.closed.contains(audience.connection) else { return .noTask }
            return commit()
        }
    }

    private static func taskProgressAudience(in state: State) -> TaskProgressAmbientAudience? {
        guard let active = state.active, let connection = state.runs[active.run]?.connection,
              Self.ambientOwner(stream: active.stream, connection: connection,
                                newestStart: state.newestStart, queued: state.queue) == connection else { return nil }
        return TaskProgressAmbientAudience(connection: connection, stream: active.stream)
    }

    var peakQueue: Int { state.withLock { $0.peakQueue } }
    public func mediaMode(connection: UUID) -> Bool { state.withLock { $0.media[connection] != nil } }
    public func withSessionUpdatePermission(connection: UUID, enqueue: @Sendable () -> Bool) -> Bool {
        state.withLock { state in
            guard !state.shuttingDown, !state.closed.contains(connection), state.duck.isEmpty,
                  state.parks.isEmpty, !state.parkOverflow, state.media[connection] == nil else { return false }
            return enqueue()
        }
    }
    public var sessionUpdatesPrivate: Bool {
        state.withLock { !$0.duck.isEmpty || !$0.parks.isEmpty || $0.parkOverflow }
    }
    /// Whether the owner's spoken duck mode (#735) is on for `connection` (tests).
    func duckMode(connection: UUID) -> Bool { state.withLock { $0.duck[connection] != nil } }
    /// The current privacy arming's token for `connection`, nil while privacy is off (#735 S-6: a device switch reads
    /// it, then changes privacy only while it is still the current one).
    func duckArming(connection: UUID) -> UUID? { state.withLock { $0.duck[connection]?.token } }
    /// The listener this router is attached to, if it is still there (#735 S-6: a device switch's stop and clip).
    var attachedListener: WebSocketListener? { state.withLock { $0.listener?.value } }

    /// Waits (at most 30 s) for queued events to be handled, then for every current run to return (tests).
    func settle() async {
        for _ in 0..<3_000 where state.withLock({ !$0.queue.isEmpty || $0.working }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        for task in state.withLock({ $0.runs.values.compactMap(\.task) }) { await task.value }
    }
}
// swiftlint:enable type_body_length

/// Voice recognition and the deadline share the generation lock before voice handling needs the router lock.
private final class ClipDaemonPrivacy: Sendable {
    private struct State {
        var generation: ClipRecordingGeneration?
        var pending: Set<UUID> = []

        mutating func revoke() {
            generation?.revoke()
            generation = nil
        }
    }
    private let state = Mutex(State())

    func generation() -> ClipRecordingGeneration? {
        state.withLock {
            guard $0.pending.isEmpty else { return nil }
            if $0.generation == nil { $0.generation = ClipRecordingGeneration() }
            return $0.generation
        }
    }

    func revoke() { state.withLock { $0.revoke() } }

    func setVoiceEntry(_ pending: Bool, child: UUID) {
        state.withLock {
            if pending {
                $0.pending.insert(child)
                $0.revoke()
            } else {
                $0.pending.remove(child)
            }
        }
    }
}

extension AmbientRightyoRouter {
    fileprivate struct ClipReservation {
        let clip: OwnerClip
        let run: UUID
        let permission: ClipCapturePermission
        let meetingProfile: MeetingProfile?
        var meetingProfileChanged = false
        var armed = false
    }

    /// Hold the recorder slot and bind it to this run and the current child and daemon privacy generations.
    func reserveOwnerClip(_ clip: OwnerClip) throws {
        try state.withLock { state in
            guard state.clipReservation == nil else { throw OwnerClip.Failure.busy }
            guard let active = state.recordingStream, let generation = state.recordingGeneration(),
                  let permission = active.pipeline.ownerClipPermission(daemon: generation) else {
                throw OwnerClip.Failure.privacy
            }
            let profile = state.newestConnection.flatMap { state.meeting[$0]?.profile }
            state.clipReservation = ClipReservation(clip: clip, run: active.run, permission: permission,
                                                    meetingProfile: profile)
        }
    }

    func armOwnerClip(_ clip: OwnerClip) throws {
        try state.withLock { state in
            guard let reservation = state.clipReservation, reservation.clip === clip, !reservation.armed,
                  let active = state.recordingStream, active.run == reservation.run else {
                throw OwnerClip.Failure.streamChanged
            }
            guard reservation.permission.isValid else { throw OwnerClip.Failure.privacy }
            guard !reservation.meetingProfileChanged else { throw OwnerClip.Failure.modeChanged }
            guard active.pipeline.startOwnerClip(clip, permission: reservation.permission) else {
                throw reservation.permission.isValid ? OwnerClip.Failure.streamChanged : OwnerClip.Failure.privacy
            }
            state.clipReservation?.armed = true
        }
    }

    func releaseOwnerClip(_ clip: OwnerClip) {
        state.withLock { if $0.ownerClip === clip { $0.clipReservation = nil } }
    }

    private func clipVoicePrivacyObserver() -> @Sendable (Bool) -> Void {
        let privacy = state.withLock(\.clipPrivacy)
        let child = UUID()
        return { [recognized = configuration.clipVoiceEntryRecognized] pending in
            privacy.setVoiceEntry(pending, child: child)
            if pending { recognized?() }
        }
    }

    @TaskLocal static var beforeAudioHandoff: (@Sendable () -> Void)?
    @TaskLocal static var beforePrivateHandoff: (@Sendable () -> Void)?
    @TaskLocal fileprivate static var gapDetail: (@Sendable (String) -> Void)?

    fileprivate struct PrivateAdmission: Sendable {
        let connection: UUID
        let period: UUID
        let byteCount: Int
    }

    fileprivate struct AudioAdmission: Sendable {
        let startID: UInt64
        let privacy: PrivateAdmission?
        let clipPermission: ClipCapturePermission?
    }

    fileprivate typealias AdmittedAudio = (event: AmbientAudioEvent, admission: AudioAdmission)
}

extension AmbientRightyoRouter.State {
    fileprivate var recordingStream: AmbientRightyoRouter.Active? {
        guard !shuttingDown, clipStreamOpen, let active, active.startID == newestStartID,
              let run = runs[active.run], !run.ending, newestConnection == run.connection else { return nil }
        return active
    }

    fileprivate mutating func recordingGeneration() -> ClipRecordingGeneration? {
        guard duck.isEmpty, parks.isEmpty, !parkOverflow else { return nil }
        return clipPrivacy.generation()
    }

    fileprivate mutating func segmentClipPermission(
        _ event: AmbientAudioEvent, privateAdmission: AmbientRightyoRouter.PrivateAdmission?
    ) -> ClipCapturePermission? {
        guard case .segment = event, privateAdmission == nil, let active = recordingStream,
              let generation = recordingGeneration() else { return nil }
        return active.pipeline.ownerClipPermission(daemon: generation)
    }

    fileprivate func revokeClipPrivacy() {
        clipPrivacy.revoke()
        ownerClip?.discard(.privacy)
    }

    fileprivate mutating func revoke(stream: UUID) {
        newestConnection = nil
        latest = latest.filter { $0.value != stream }
        for (id, run) in runs where run.stream == stream {
            runs[id]?.failureReported = true
            run.sessionChange?.finish()
        }
    }

    fileprivate mutating func privateAdmission(_ event: AmbientAudioEvent) -> AmbientRightyoRouter.PrivateAdmission? {
        guard case .segment(_, _, let bytes) = event, let connection = newestConnection else { return nil }
        // Only until this start restores privacy can another connection or park supply its wish.
        guard duck[connection] != nil || (newestStartID != restoredStartID &&
            AmbientRightyoRouter.privacySource(except: connection, in: self) != nil) else { return nil }
        let period = privatePeriods[connection] ?? UUID()
        privatePeriods[connection] = period
        return .init(connection: connection, period: period, byteCount: bytes.count)
    }

    fileprivate mutating func endPrivatePeriod(_ connection: UUID) {
        privatePeriods[connection] = nil
        for index in queuedAdmissions.indices.reversed() {
            guard queuedAdmissions[index].privacy?.connection == connection,
                  case .segment(let stream, let sequence, _) = queue[index] else { continue }
            if active?.startID == queuedAdmissions[index].startID {
                // Keep only the accounting slot. Its ordered handoff selects the same child as ordinary send,
                // including after a reload, and cannot pass earlier public or already-dequeued input.
                // Ordinary queue eviction still excludes slots that would never have reached send.
                queue[index] = .segment(stream: stream, sequence: sequence, bytes: Data())
            } else {
                // Leading drops set no baseline. An interior drop uses the child's bounded gap fill (#1341).
                removeQueued(at: index)
            }
        }
    }

    @discardableResult fileprivate mutating func removeQueued(at index: Int) -> AmbientRightyoRouter.AdmittedAudio {
        (queue.remove(at: index), queuedAdmissions.remove(at: index))
    }
}

extension AmbientRightyoRouter {
    /// Keyed by its own id, not its stream's: a reload (#405) gives one stream a second run.
    struct Run {
        let stream: UUID
        let connection: UUID
        let pipeline: RightyoAmbientPipeline
        let since = Date()
        var reaped = false
        /// Swapped out by a reload (#405): its stream lives on in a newer run, so its end is logged, never reported.
        var replaced = false
        /// Its child has ended and its end is being logged; a reload no longer replaces it (#405).
        var ending = false
        var sessionChange: AmbientSessionChangeWait?
        var failureReported = false
        /// Order of retirement (EOF sent), so the oldest retired child is the one forced out (#366).
        var retiredAt: Int?
        var forced = false
        /// Why the gate ended the stream (idle, final, malformed, …), reported in `ambient_ended` (#282).
        var gateEnd: AmbientStreamEndReason?
        var task: Task<Void, Never>?
    }
    /// A stream destination retained across reloads. Its binding and owner grant are resolved before admission;
    /// the router never awaits binding resolution.
    struct Destination: Sendable {
        let target: String
        let binding: String
        let policyGeneration: TargetPolicyGeneration?

        init(target: String, binding: String, policyGeneration: TargetPolicyGeneration? = nil) {
            (self.target, self.binding, self.policyGeneration) = (target, binding, policyGeneration)
        }
    }

    /// The stream feeding audio now, retaining its destination and opening selection generation (#636).
    struct Active {
        let stream: UUID
        let startID: UInt64
        let run: UUID
        let pipeline: RightyoAmbientPipeline
        let since: Date
        let selection: UUID?
        let target: String
        let binding: String
        let policyGeneration: TargetPolicyGeneration?
    }
}

extension AmbientRightyoRouter {
    /// Closes the child's input and stops it; once it is reaped it no longer counts against `maxLiveChildren`.
    /// `grace` shortens the stop (#405); nil keeps the configured timing.
    fileprivate func retire(_ id: UUID, grace: TimeInterval? = nil) {
        let pipeline = state.withLock { state -> RightyoAmbientPipeline? in
            guard let run = state.runs[id] else { return nil }
            if run.retiredAt == nil {
                state.retirements += 1
                state.runs[id]?.retiredAt = state.retirements
            }
            return run.pipeline
        }
        guard let pipeline else { return }
        pipeline.finishInput()
        Task {
            if let grace { await pipeline.stop(grace: grace) } else { await pipeline.stop() }
            self.state.withLock { $0.runs[id]?.reaped = true }
        }
    }

    /// The gate's events, in order: spawn, feed, retire.
    fileprivate func handle(_ admitted: AdmittedAudio) {
        let event = admitted.event
        defer {
            switch event {
            case .started, .ended: taskProgressOwnerChanged()
            case .segment: break
            }
        }
        switch event {
        case .started(let stream, let connection, let scope):
            guard let destination = destination(for: scope) else {
                return refuse(stream, connection: connection, target: scope.target,
                              reason: "target_binding_unavailable")
            }
            start(stream, startID: admitted.admission.startID, connection: connection,
                  destination: destination, selection: scope.selection)
        case .segment(let stream, let sequence, let bytes):
            forward(stream: stream, sequence: sequence, bytes: bytes, admission: admitted.admission)
        case .ended(let stream, let reason):
            let run = state.withLock { state -> UUID? in
                for (id, run) in state.runs where run.stream == stream { state.runs[id]?.gateEnd = reason }
                guard let active = state.active, active.stream == stream else { return nil }
                state.active = nil
                return active.run
            }
            if let run { retire(run) }
        }
    }

    /// The sequence stays beside its PCM until the same ordered child enqueue accepts both.
    private func forward(stream: UUID, sequence: Int, bytes: Data, admission: AudioAdmission) {
        if let privacy = admission.privacy {
            return sendPrivate(bytes, stream: stream, sequence: sequence, startID: admission.startID,
                               admission: privacy)
        }
        let pipeline = state.withLock { state -> RightyoAmbientPipeline? in
            guard let active = state.active, active.startID == admission.startID, active.stream == stream,
                  state.runs[active.run]?.ending == false else { return nil }
            return active.pipeline
        }
        guard let pipeline else { return }
        Self.beforeAudioHandoff?()
        let result = pipeline.send(audio: bytes, sequence: sequence, clipPermission: admission.clipPermission)
        // Refused input means the child is gone; overload still drops oldest audio without blocking the gate.
        if !result.accepted { inputClosed(stream, pipeline: pipeline) }
    }

    private func sendPrivate(_ bytes: Data, stream: UUID, sequence: Int, startID: UInt64, admission: PrivateAdmission) {
        Self.beforePrivateHandoff?()
        let gap = Mutex<String?>(nil)
        let failed = Self.$gapDetail.withValue({ detail in gap.withLock { $0 = detail } }, operation: {
            state.withLock { state -> RightyoAmbientPipeline? in
                guard let active = state.active, active.startID == startID, let run = state.runs[active.run],
                      run.connection == admission.connection, !run.ending else { return nil }
                let accepted: Bool
                if state.privatePeriods[run.connection] == admission.period, state.duck[run.connection] != nil {
                    accepted = active.pipeline.send(audio: bytes, sequence: sequence).accepted
                } else {
                    accepted = active.pipeline.withhold(sequence: sequence, byteCount: admission.byteCount).accepted
                }
                return accepted ? nil : active.pipeline
            }
        })
        if let detail = gap.withLock({ $0 }) { emit("ambient_gap_filled", detail: detail) }
        if let failed { inputClosed(stream, pipeline: failed) }
    }

    // The diagnostic sink can call the router. Deliver it after leaving the private handoff's lock.
    private func reportGap(_ detail: String) {
        if let capture = Self.gapDetail { return capture(detail) }
        emit("ambient_gap_filled", detail: detail)
    }

    /// Handles queued events in order until none is left (#366), once any reload in progress is done (#405). A reload
    /// is bounded: a launch, then at most a short forced stop of a refused child.
    fileprivate func drainQueue() async {
        while state.withLock({ $0.reloading }) { try? await Task.sleep(for: .milliseconds(10)) }
        while let event = state.withLock({ state -> AdmittedAudio? in
            guard !state.queue.isEmpty else {
                state.working = false
                Self.pruneClosed(in: &state)
                return nil
            }
            state.working = true
            return state.removeQueued(at: 0)
        }) {
            await work(event)
        }
    }

    /// One queued event. A start that is no longer the newest, or that the gate already ended other than on its
    /// final segment, is skipped: it neither forces a child out nor spawns. The newest makes room first, then
    /// every event is handled as it would be inline.
    private func work(_ admitted: AdmittedAudio) async {
        if case .started(_, _, let scope) = admitted.event {
            guard isLive(admitted) else { return }
            // A binding refusal keeps queue order and dead-start pruning, but never evicts a child just to refuse.
            if destination(for: scope) != nil { await makeRoom(for: admitted.admission.startID) }
            guard isLive(admitted) else { return }
        }
        handle(admitted)
    }

    /// The newest start, not shutting down, and not ended by the gate except on its final segment.
    private func isLive(_ start: AdmittedAudio) -> Bool {
        state.withLock { state in
            guard !state.shuttingDown, state.newestStartID == start.admission.startID else { return false }
            return !zip(state.queue, state.queuedAdmissions).contains { event, admission in
                guard case .ended(_, let reason) = event else { return false }
                return admission.startID == start.admission.startID && reason != .final
            }
        }
    }

    /// Queues `event`, keeping the queue small whatever an admitted client sends (#366): a start drops every queued
    /// event of an older queued start (never spawned, now superseded); a segment is kept only for the newest
    /// start, at most `maxQueuedSegments` of them, oldest dropped; an end is kept only for a stream with a child or
    /// the newest start. What stays is the newest start and its audio plus the ends of streams with children.
    fileprivate static func enqueue(_ admitted: AdmittedAudio, into state: inout State) {
        switch admitted.event {
        case .started:
            // The gate ends one start before issuing the next. Everything after a queued start belongs to it.
            if let old = state.queue.firstIndex(where: { if case .started = $0 { true } else { false } }) {
                state.queue.removeSubrange(old...)
                state.queuedAdmissions.removeSubrange(old...)
            }
        case .segment:
            let queued = state.queue.filter { if case .segment = $0 { true } else { false } }.count
            if queued >= maxQueuedSegments,
               let oldest = state.queue.firstIndex(where: { if case .segment = $0 { true } else { false } }) {
                state.removeQueued(at: oldest)
            }
        case .ended: break
        }
        state.queuedAdmissions.append(admitted.admission)
        state.queue.append(admitted.event)
        state.peakQueue = max(state.peakQueue, state.queue.count)
    }

    /// Every start keeps its pre-admission binding. Configured streams also retain their original owner grant;
    /// no startup hint, listing or asynchronous resolution belongs in this router.
    private func destination(for scope: AmbientStreamScope) -> Destination? {
        guard let binding = scope.binding, !binding.isEmpty else { return nil }
        guard scope.target != configuration.target || scope.policyGeneration != nil else { return nil }
        return Destination(target: scope.target, binding: binding, policyGeneration: scope.policyGeneration)
    }

    /// Only a start able to spawn may make room. Refusals still queue behind work/reload already in flight.
    fileprivate func mustMakeRoom(for event: AmbientAudioEvent, _ state: State) -> Bool {
        guard case .started(_, _, let scope) = event, !state.shuttingDown,
              destination(for: scope) != nil else { return false }
        return Self.full(state)
    }

    private static func forcingOrder(_ run: Run) -> (Int, Int) {
        (run.gateEnd == .superseded ? 0 : 1, run.retiredAt ?? 0)
    }

    fileprivate static func full(_ state: State) -> Bool {
        state.runs.values.filter { !$0.reaped }.count >= maxLiveChildren || state.runs.count >= maxRuns
    }

    /// Forces out the oldest retired child, one at a time, until a slot is free or none is left to force: EOF,
    /// SIGTERM after `forcedStopGrace`, SIGKILL after as long again, then up to 2 s for the group to settle, so up
    /// to about 3 s each. It is counted as reaped once that returns, even if only SIGKILL had been sent by then (the
    /// group finishes on its own). Its run is never cancelled; it gets up to 1 s more to return, and a dispatch it
    /// had not made is lost (the device moved, #366). Only the newest live start forces anything out.
    /// A superseded child goes first: forcing out one whose stream ended normally (final, idle) could cut off that
    /// device's last utterance.
    private func makeRoom(for startID: UInt64) async {
        while true {
            let victim = state.withLock { state -> (UUID, RightyoAmbientPipeline)? in
                guard !state.shuttingDown, state.newestStartID == startID, Self.full(state),
                      let (id, run) = state.runs
                        .filter({ $0.value.retiredAt != nil && !$0.value.reaped && !$0.value.forced })
                        .min(by: { Self.forcingOrder($0.value) < Self.forcingOrder($1.value) }) else { return nil }
                state.runs[id]?.forced = true
                return (id, run.pipeline)
            }
            guard let (id, pipeline) = victim else { return }
            emit("ambient_retired_forced", detail: nil)
            await pipeline.stop(grace: Self.forcedStopGrace)
            state.withLock { $0.runs[id]?.reaped = true }
            for _ in 0..<50 where state.withLock({ $0.runs[id] != nil }) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// The active child refused audio: end its stream at the gate and tell the peer, once. Only while `pipeline` is
    /// still the active one: a segment that raced to a child a reload just replaced (#405) ends nothing.
    func inputClosed(_ stream: UUID, pipeline: RightyoAmbientPipeline) {
        let closed = state.withLock { state -> (run: UUID, connection: UUID)? in
            guard let active = state.active, active.stream == stream, active.pipeline === pipeline,
                  state.runs[active.run]?.ending == false,
                  let connection = state.runs[active.run]?.connection else { return nil }
            state.active = nil
            state.runs[active.run]?.failureReported = true
            return (active.run, connection)
        }
        guard let (run, connection) = closed else { return }
        taskProgressOwnerChanged()
        let listener = state.withLock { $0.listener?.value }
        retire(run)
        emit("ambient_input_closed", detail: nil)
        Task { await listener?.ambientFailed(stream: stream, connection: connection,
                                             message: "ambient stopped: listener input closed") }
    }

    /// The drain grace's queue: labelled and serial, so it targets the overcommit root queue and fires even while the
    /// default global queue is starved (#980).
    private static let drainGrace = DispatchQueue(label: "hail.ambient.drain-grace")

    /// True once no run remains; false when `grace` passes first.
    fileprivate func drain(within grace: TimeInterval) async -> Bool {
        let id = UUID()
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let empty = state.withLock { state -> Bool in
                if state.runs.isEmpty { return true }
                state.drainWaiters[id] = waiter
                return false
            }
            if empty { return waiter.resume() }
            Self.drainGrace.asyncAfter(deadline: .now() + grace) {
                self.state.withLock { $0.drainWaiters.removeValue(forKey: id) }?.resume()
            }
        }
        return state.withLock { $0.runs.isEmpty }
    }

    fileprivate func start(_ stream: UUID, startID: UInt64, connection: UUID,
                           destination: Destination, selection: UUID?) {
        let (listener, refusal) = state.withLock { state -> (WebSocketListener?, String?) in
            if state.shuttingDown { return (nil, "stopping") }
            if Self.full(state) { return (nil, "busy") }
            // Before the child is made (#941), so it is launched start-private while privacy is parked.
            restorePrivacy(to: connection, in: &state)
            state.restoredStartID = startID
            return (state.listener?.value, state.listener?.value == nil ? "stopping" : nil)
        }
        guard let listener, refusal == nil else {
            return refuse(stream, connection: connection, target: destination.target, reason: refusal ?? "stopping")
        }
        let pipeline: RightyoAmbientPipeline
        do {
            pipeline = try makePipeline(connection: connection, stream: stream,
                                        destination: destination, selection: selection, listener: listener)
        } catch {
            return refuse(stream, connection: connection, target: destination.target, reason: Self.describe(error))
        }
        configuration.childMade?(connection)
        let refused = state.withLock { state -> String? in
            if state.shuttingDown { return "stopping" }
            // Fail closed (#941): a child that may have been made public while privacy is parked never hears audio.
            if !Self.admitsPrivacy(connection, in: state) { return "private" }
            let id = register(pipeline, stream: stream, connection: connection, target: destination.target,
                              selection: selection, in: &state)
            state.active = Active(stream: stream, startID: startID, run: id, pipeline: pipeline, since: Date(),
                                  selection: selection, target: destination.target, binding: destination.binding,
                                  policyGeneration: destination.policyGeneration)
            // Under register's own lock (MM-E): a parked or stale-held mode reaches this child as its first mode write.
            carryModes(to: connection, stream: stream, pipeline: pipeline, in: &state)
            return nil
        }
        guard let refused else { return }
        Task { await pipeline.stop() }
        if refused == "private" { refuse(stream, connection: connection, target: destination.target, reason: refused) }
    }

    /// One child for `connection`'s stream, launched now; a refusal launches nothing. Shared by a start and a
    /// reload (#405), so a reloaded child is configured exactly as a fresh one, on the stream's `selection` (#636).
    fileprivate func makePipeline(
        connection: UUID, stream: UUID, destination: Destination, selection: UUID?,
        listener: WebSocketListener
    ) throws -> RightyoAmbientPipeline {
        let target = destination.target
        // One chain for this child's not-sent notices, behind its latest acknowledgement (#894 review).
        let notices = AmbientRefusalNotices()
        var settings = RightyoAmbientPipeline.Configuration(
            executable: configuration.executable, config: configuration.config, target: target,
            binding: destination.binding, connection: connection,
            allowSynthetic: configuration.allowSynthetic, timing: configuration.timing,
            isEcho: { [spokenReplies, hostPhrases] heard in hostPhrases.isEcho(heard) || spokenReplies.isEcho(heard) },
            onDismiss: dismissed(on: connection, target: target, listener: listener),
            onAcknowledge: acknowledged(on: connection, target: target, listener: listener, notices: notices)
        )
        settings.gapClock = configuration.gapClock
        settings.onGapFill = { [weak self] in self?.reportGap($0) }
        (settings.replyControl, settings.onAcknowledgementSkipped) = (configuration.replyControl, skipped())
        settings.heardRequests = heardRequests(on: connection, target: target, listener: listener, notices: notices)
        settings.onOverheard = overheard(on: connection, target: target, listener: listener)
        settings.onVoiceMute = voiceMuted(on: connection, target: target, listener: listener)
        settings.onVoiceMedia = voiceMedia(on: connection, target: target, listener: listener)
        settings.onTaskProgressOwner = taskProgressControls(connection: connection, stream: stream, listener: listener)
        settings.onVoiceMeeting = voiceMeeting(on: connection, target: target, listener: listener)
        // The child's privacy state, held once it exists, so its refusal is said by the state rule (round 4).
        let mark = AmbientRunMark()
        settings.onVoiceDuck = voiceDuck(on: connection, target: target, listener: listener, mark: mark)
        settings.onClipPrivacyEntry = clipVoicePrivacyObserver()
        settings.onDuckUnsupported = duckUnsupported(on: connection)
        // Privacy on (#735 S-2b): the child is launched already private, on a spawn, a respawn or a reload alike.
        settings.startPrivate = state.withLock { $0.duck[connection] != nil }
        (settings.startDeadline, settings.ackDeadline) = (configuration.startDeadline, configuration.ackDeadline)
        if let destinations = configuration.destinations {
            settings.destinations = destinations
            settings.onVoiceDestination = voiceNote(on: connection, target: target, listener: listener)
        }
        (settings.onOwnerVoice, settings.environment) = (ownerVoice(on: connection, listener: listener),
                                                         childEnvironment(for: connection))
        // The owner's voice routes (#636), from the same authorizer the listing names them with.
        settings.routing = voiceRouting(listener)
        settings.onVoiceRouteRefused = voiceRouteRefused(on: connection, target: target,
                                                        listener: listener, notices: notices)
        let dispatcher = dispatcher(for: destination, connection: connection, selection: selection,
                                    listener: listener, notices: notices, mark: mark)
        let pipeline = try RightyoAmbientPipeline(configuration: settings, dispatcher: dispatcher)
        mark.set(pipeline.privacyControl)
        mark.pipeline = pipeline
        return pipeline
    }

    // swiftlint:disable:next function_parameter_count
    private func dispatcher(
        for destination: Destination, connection: UUID, selection: UUID?, listener: WebSocketListener,
        notices: AmbientRefusalNotices, mark: AmbientRunMark
    ) -> AmbientListenerDispatcher {
        let refused = deliveryRefused(on: connection, target: destination.target, listener: listener, notices: notices)
        let bindingChanged: @Sendable () async -> Void = { [weak self] in
            let notice = AmbientSessionChangeWait(timeout: self?.configuration.sessionChangeNoticeTimeout
                ?? AmbientRightyoRouter.sessionChangeNoticeDeadline)
            // Claim the exact child before suspending. Input closure, microphone audio and reload now defer.
            let claimed = self?.state.withLock { state -> UUID? in
                guard let pipeline = mark.pipeline,
                      let id = state.runs.first(where: { $0.value.pipeline === pipeline })?.key,
                      state.runs[id]?.replaced == false, state.runs[id]?.ending == false,
                      state.runs[id]?.failureReported == false else { return nil }
                if state.active?.run == id { state.ownerClip?.discard(.streamChanged) }
                state.runs[id]?.ending = true
                state.runs[id]?.sessionChange = notice
                return id
            }
            guard let id = claimed else { return }
            self?.retire(id)
            await AmbientSessionChangeWait.$current.withValue(notice) {
                let task = refused(nil, .bindingMismatch)
                await notice.wait()
                // Cancellation starts PreparedWebSocketReply's abandoned-send watchdog as well.
                task.cancel()
                notices.acknowledgement?.cancel()
            }
        }
        let configured = destination.target == configuration.target
        return AmbientListenerDispatcher(listener: listener, audit: configuration.audit, selection: selection,
                                         streamTarget: destination.target, refusalNotices: notices,
                                         binding: destination.binding, policyGeneration: destination.policyGeneration,
                                         bindingChanged: configured ? bindingChanged : nil)
    }

    private func voiceRouting(_ listener: WebSocketListener) -> RightyoVoiceRouting? {
        guard let routes = listener.authorizer.voiceRoutes else { return nil }
        return RightyoVoiceRouting(routes: routes) { [weak listener] target in
            await listener?.voiceRouteBinding(target)
        }
    }

    private func taskProgressControls(
        connection: UUID, stream: UUID, listener: WebSocketListener
    ) -> @Sendable (TaskProgressOwnerControl) async -> Bool {
        { [weak listener] command in
            await listener?.taskProgressOwner(command, connection: connection, stream: stream) ?? false
        }
    }

    /// Registers a run for `pipeline` under the caller's lock and returns its id. The task is created under the lock,
    /// so the run's own removal cannot precede its registration. The run's own task emits `ambient_started` first, so
    /// it always precedes that run's `ambient_ended`, even when a child exits at once beside another live run (#273).
    /// A reload's run (#405) emits `ambient_reloaded` first for the same reason: a new child that fails at once must
    /// leave its failure, not the reload, as the last event. A child whose connection was torn down while it was made
    /// is registered like any other: `closed`, recorded by `stop(connection:)`, refuses its mode entries (#735).
    func register(_ pipeline: RightyoAmbientPipeline, stream: UUID, connection: UUID, target: String,
                  reload: Bool = false, selection: UUID? = nil,
                  in state: inout State) -> UUID {
        let id = UUID()
        state.runs[id] = Run(stream: stream, connection: connection, pipeline: pipeline)
        if !state.shuttingDown, !state.closed.contains(connection) {
            state.streamTargets[connection] = target
            // The session owns the current-selection mirror. A long-lived stream can carry an older
            // opening generation and must never overwrite that mirror here.
        }
        // A new or reloaded child starts with media mode off (#551). Told under the same lock `setMedia` changes it
        // under, so it can never miss a change made while it was starting.
        if state.media[connection] != nil || state.meeting[connection] != nil {
            reportModes(to: pipeline, connection: connection, in: state)
        }
        // Duck mode (#735) likewise; the pipeline writes it once the child's `started` says it takes it. Always told,
        // so a child launched start-private (S-2b) whose privacy ended meanwhile is written off once it confirms.
        pipeline.reportDuck(state.duck[connection] != nil)
        // An entry still awaiting its announcement answers for this child too (#735 S-8 HS-C round 2), within the
        // child's own bound from now (round 4); while private after "unavailable", a recovery entry announces it.
        registerPrivacy(pipeline, connection: connection, target: target,
                        in: &state)
        state.runs[id]?.task = Task { [weak self] in
            if reload { self?.emit("ambient_reloaded", detail: nil) }
            self?.emit("ambient_started", connection: connection, detail: nil)
            await self?.run(pipeline, id: id, stream: stream, connection: connection)
        }
        return id
    }

    /// Resolve a connection on-change before its persona guard and retain it only on the same meeting arming.
    /// The caller is an async clip task; the listener/session hop never happens under the router lock.
    func meetingClipTarget(_ change: AmbientMeetingChange, target: String?, connection: UUID,
                           listener: WebSocketListener?) async -> String? {
        let resolved: String?
        if let target { resolved = target } else {
            resolved = await listener?.ambientClipTarget(connection: connection)
        }
        if change.on {
            state.withLock { state in
                if state.meeting[connection]?.token == change.token { state.meeting[connection]?.target = resolved }
            }
        }
        return resolved
    }

    /// Last child-admitted destination for diagnostics/tests only. Device/system clips use ambientClipTarget;
    /// child callbacks retain their captured target. A refused start never becomes an admitted destination.
    func streamTarget(on connection: UUID) -> String? {
        state.withLock { $0.streamTargets[connection] }
    }

    /// Plays an acknowledgement clip on the phone that heard an admitted request (rightyo#105), in the addressed
    /// persona's voice or the `default` folder's, then logs tokens and counts only: the persona key comes from the
    /// clip folders, never from transcript text. `rightyo_ms` and `host_ms` are separate clocks, never summed. Its task
    /// is left with `notices`, so a not-sent notice for the same request waits for it (#894 review); it is not delayed.
    /// It respects the connection's privacy reply hold (#913): an acknowledgement whose frames would be sent once
    /// privacy is decided is not, and logs `outcome=suppressed_privacy`.
    private func acknowledged(
        on connection: UUID, target: String, listener: WebSocketListener, notices: AmbientRefusalNotices
    ) -> (@Sendable (AmbientAckRequest) -> Void)? {
        guard let library = configuration.acknowledgements else { return nil }
        let hold = configuration.acknowledgementHold
        return { [weak self, weak listener] request in
            notices.acknowledging(Task { [weak self] in
                let named = request.persona.flatMap { library.clips[$0] == nil ? nil : $0 }
                guard let persona = named ?? (library.clips["default"] == nil ? nil : "default"),
                      let (index, clip) = library.next(for: persona) else {
                    self?.emit("ambient_acknowledged", detail: "outcome=skipped reason=no_clips")
                    return
                }
                await hold?()
                let outcome = await listener?.acknowledgeAmbient(connection: connection, target: target, clip: clip,
                                                                 heldWhilePrivate: true) ?? "no_connection"
                let host = request.readAt.duration(to: .now).components
                let hostMs = host.seconds * 1_000 + host.attoseconds / 1_000_000_000_000_000
                self?.emit("ambient_acknowledged", detail: "persona=\(persona) clip=\(index) "
                           + "rightyo_ms=\(request.rightyoMs) host_ms=\(hostMs) outcome=\(outcome)")
            })
        }
    }

    /// Carries a host-local request key through heard delivery and completion (#923). Neither words nor keys log.
    func heardRequests(
        on connection: UUID, target: String, listener: WebSocketListener, notices: AmbientRefusalNotices
    ) -> AmbientHeardRequests {
        let refused = deliveryRefused(on: connection, target: target, listener: listener, notices: notices)
        return AmbientHeardRequests(show: { [weak listener] request, text in
            await listener?.showAmbientHeard(connection: connection, target: target, text: text, request: request)
        }, finish: { [weak listener] request, refusal in
            if let refusal { _ = refused(request, refusal) } else if let request {
                await listener?.finishHeardRequest(request, connection: connection)
            }
        })
    }

    /// Shows the phone that heard a turn RightyO did not send (#398), within the scope that phone asked for, with a
    /// known guest's name (#434) when it can show one. Nothing is logged: text and name are transcript content.
    private func overheard(
        on connection: UUID, target: String, listener: WebSocketListener
    ) -> @Sendable (String, Bool, String?) async -> Void {
        return { [weak listener] text, owner, name in
            await listener?.showAmbientOverheard(
                connection: connection, target: target, text: text, owner: owner, name: name
            )
        }
    }

    /// A request RightyO marked not to acknowledge (rightyo#132) plays nothing; its skip is logged with labels and
    /// numbers only, never transcript text.
    private func skipped() -> @Sendable (AmbientAckSkip) -> Void {
        { [weak self] skip in self?.emit("ambient_acknowledged", detail: skip.detail) }
    }

    /// A `dismiss` with `playback` in scope stops reply playback on its connection (#309) before it is logged, so
    /// the diagnostic says what happened; any other dismissal is logged at once. Neither ends the stream. The owner's
    /// stop is then confirmed out loud on that connection (#418), after the stop, so the stop never cuts it.
    private func dismissed(
        on connection: UUID, target: String, listener: WebSocketListener
    ) -> @Sendable (RightyoDismissReceipt) -> Void {
        return { [weak self, weak listener] receipt in
            guard receipt.stopsPlayback else {
                self?.emit("ambient_dismissed", detail: Self.describe(receipt, playback: "none"))
                return
            }
            let position = listener?.replyAudioQueue.captureStop(connection, orderingControl: true)
            Task { [weak self] in
                let playback = await listener?.stopReplyPlayback(
                    connection: connection, markQueuedAudio: true, queueStop: position
                ) ?? "no_connection"
                self?.emit("ambient_dismissed", detail: Self.describe(receipt, playback: playback))
                await self?.confirmStop(receipt, playback: playback, on: connection, target: target, listener: listener)
            }
        }
    }

    /// The owner's spoken mute stops playback, then sends the mute flag while publication remains held.
    /// Confirmation text/PCM follows under mute; it is retained silently for replay. Unmute sends its flag first.
    /// A peer without reply mute gets a cancelling stop and an honest "Stopped." confirmation. Logs tokens only.
    /// Voice mute/unmute commands on one connection run in the order said.
    private func voiceMuted(
        on connection: UUID, target: String, listener: WebSocketListener
    ) -> @Sendable (Bool) -> Void {
        let chain = SerialTaskChain()
        return { [weak self, weak listener] muted in
            chain.enqueue { [weak self, weak listener] in
                await self?.carryOutVoiceMute(muted, on: connection, target: target, listener: listener)
            }
        }
    }

    /// One voice mute or unmute, as `voiceMuted` describes; returns once its frames are sent and it is logged.
    private func carryOutVoiceMute(
        _ muted: Bool, on connection: UUID, target: String, listener: WebSocketListener?
    ) async {
        let supported = await listener?.acceptsReplyMute(connection: connection) ?? false
        var mute = supported ? "pending" : "unsupported"
        if !muted, supported { mute = await listener?.setReplyMute(false, connection: connection) ?? "" }
        var playback = "none"
        if muted {
            let result = await listener?.muteReplyPlayback(connection: connection)
            playback = result?.playback ?? "no_connection"
            mute = result?.mute ?? "no_connection"
        }
        let persona = supported ? (muted ? AmbientStopConfirmation.muted : AmbientStopConfirmation.unmuted)
            : (muted ? AmbientStopConfirmation.stopped : nil)
        var confirm = "none"
        if let persona { confirm = await confirmVoiceMute(persona, on: connection, target: target, listener: listener) }
        emit("ambient_voice_mute", detail: "muted=\(muted) mute=\(mute) playback=\(playback) confirm=\(confirm)")
    }

    /// One confirmation clip from `persona`'s reserved folder, sent like the stop confirmation; its outcome token.
    /// `heldWhilePrivate` (#913) has it respect the privacy reply hold; one the hold refused is `suppressed_privacy`.
    func confirmVoiceMute(
        _ persona: String, on connection: UUID, target: String, listener: WebSocketListener?,
        heldWhilePrivate: Bool = false
    ) async -> String {
        guard let library = configuration.acknowledgements,
              let pick = AmbientStopConfirmation.clip(persona, in: library) else { return "no_clips" }
        let outcome = await listener?.acknowledgeAmbient(connection: connection, target: target,
                                                         clip: pick.clip, heldWhilePrivate: heldWhilePrivate)
            ?? "no_connection"
        hostPhrases.observe(pick.clip, outcome: outcome)
        guard outcome != "suppressed_privacy" else { return outcome }
        return "\(pick.persona)/\(pick.index):\(outcome)"
    }

    /// Plays the stop confirmation clip (#418) on the connection that said stop, through the same guarded path as an
    /// acknowledgement: only that connection, never the Mac, never the agent session. Once sent, its words are held
    /// as a host phrase, so hearing them back, however short, is echo rather than a request or an overheard turn; an
    /// undelivered clip is never held. Final enqueue shares the device-stop lock; accepted reports retire pending
    /// clips. A RightyO dismissal reaching this method before the report is recorded can already have enqueued
    /// bytes that cannot be recalled. PR 3 must mitigate this bound by dropping host stop-confirmation clips on the
    /// device shortly after its local stop; that device behavior is deferred. Logs tokens only.
    func confirmStop(
        _ receipt: RightyoDismissReceipt, playback: String, on connection: UUID, target: String,
        listener: WebSocketListener?
    ) async {
        let token = UUID()
        let refusal = await listener?.withLiveConnection(connection: connection) { [self] in
            registerStopConfirmation(token, connection: connection)
        } ?? "connection_closed"
        if let refusal {
            emit("ambient_stop_confirmed", detail: "outcome=skipped reason=\(refusal)")
            return
        }
        defer { removeStopConfirmation(token, connection: connection) }
        guard let library = configuration.acknowledgements else { return }
        if let reason = AmbientStopConfirmation.skipReason(for: receipt, playback: playback) {
            emit("ambient_stop_confirmed", detail: "outcome=skipped reason=\(reason)")
            return
        }
        guard let wanted = AmbientStopConfirmation.persona(for: receipt, playback: playback),
              let pick = AmbientStopConfirmation.clip(wanted, in: library) else {
            emit("ambient_stop_confirmed", detail: "outcome=skipped reason=no_clips")
            return
        }
        await configuration.acknowledgementHold?()
        let outcome = await listener?.confirmAmbientStop(
            connection: connection, target: target, clip: pick.clip
        ) { [self] enqueue in
            state.withLock { state in
                guard state.stopConfirmations[connection]?.contains(token) == true else { return false }
                if let stopped = state.deviceVoiceStops[connection],
                   stopped.duration(to: configuration.voiceStopClock()) < .seconds(10) { return false }
                return enqueue()
            }
        } ?? "no_connection"
        if let reason = stopConfirmationSkip(outcome, connection: connection) {
            emit("ambient_stop_confirmed", detail: "outcome=skipped reason=\(reason)")
            return
        }
        hostPhrases.observe(pick.clip, outcome: outcome)
        emit("ambient_stop_confirmed", detail: "clip=\(pick.persona)/\(pick.index) outcome=\(outcome)")
    }

    private func stopConfirmationSkip(_ outcome: String, connection: UUID) -> String? {
        if outcome == "no_connection" { return "connection_closed" }
        guard outcome == "device_stopped" else { return nil }
        return state.withLock {
            $0.closed.contains(connection) || $0.latest[connection] == nil ? "connection_closed" : "device_stopped"
        }
    }

    private func run(
        _ pipeline: RightyoAmbientPipeline, id: UUID, stream: UUID, connection: UUID
    ) async {
        var failure: String?
        let detail: String
        do {
            let summary = try await RightyoGuardRefusal.$current.withValue(RightyoGuardRefusal()) {
                try await pipeline.run()
            }
            let echo = await pipeline.echoDropped
            let gateEnd = state.withLock { $0.runs[id]?.gateEnd.map { "\($0)" } } ?? "none"
            detail = "delivered=\(summary.delivered) written=\(summary.child.writtenBytes)"
                + " dropped=\(summary.child.droppedBytes) echo=\(echo) ended=\(gateEnd) exit=\(summary.exit)"
        } catch {
            let described = Self.describe(error)
            (failure, detail) = (described, described)
            // A child that could not keep privacy (#735 S-2b, S-8: no ack) was killed and is not admitted; privacy
            // stays on.
            if let refusal = error as? RightyoPrivacyRefusal, refusal != .unsupportedChild {
                let reason = refusal == .unconfirmedStart ? "unconfirmed" : "unacknowledged"
                emit("ambient_privacy_start", connection: connection, detail: "outcome=refused reason=\(reason)")
            }
        }
        // A reload's replaced child (#405) is marked `replaced`, so `haild doctor` does not read its end as a failure.
        // Read and `ending` set in one lock, with no suspension before the emit: a reload cannot replace this run
        // once its end is decided, so the mark always matches.
        let replacedNow = state.withLock { state -> Bool in
            state.runs[id]?.ending = true
            return state.runs[id]?.replaced == true
        }
        emit("ambient_ended", detail: (replacedNow ? "replaced " : "") + detail)
        let (stillActive, replaced, reported, sessionChanged, listener, waiters) = state.withLock { state in
            let run = state.runs.removeValue(forKey: id)
            let replaced = run?.replaced ?? false
            Self.pruneClosed(in: &state)
            // By identity, not stream: after a reload (#405) the stream is the same but the active run is not.
            let active = state.active?.run == id
            if active { state.active = nil }
            let waiters = state.runs.isEmpty ? Array(state.drainWaiters.values) : []
            if state.runs.isEmpty { state.drainWaiters = [:] }
            return (active, replaced, run?.failureReported == true, run?.sessionChange != nil,
                    state.shuttingDown ? nil : state.listener?.value, waiters)
        }
        waiters.forEach { $0.resume() }
        if stillActive { taskProgressOwnerChanged() }
        // A clean run whose stream already ended is the normal path; anything else ends the stream and tells
        // the phone, even a refusal after the stream ended (for example confirmation required). A run a reload
        // replaced is only logged above: its stream lives on in the new child, so even a non-zero exit stays here.
        guard !replaced, !reported, failure != nil || stillActive, let listener else { return }
        let message = sessionChanged ? AmbientSessionChange.stopped : "ambient stopped: \(failure ?? "listener exited")"
        await listener.ambientFailed(stream: stream, connection: connection, message: message)
    }

    private func refuse(_ stream: UUID, connection: UUID, target: String, reason: String) {
        emit("ambient_refused", detail: reason)
        // A start refused while private (#735 S-2b): nothing listens, privacy stays on, and the owner is told by the
        // state rule (round 4), as a child's refusal is.
        announceRefusal(nil, connection: connection, target: target)
        let listener = state.withLock { $0.listener?.value }
        Task { await listener?.ambientFailed(stream: stream, connection: connection,
                                             message: "ambient unavailable: \(reason)") }
    }

    /// Tokens and counts only (rightyo#98). `playback` is the outcome token from `stopReplyPlayback` (#309), or
    /// `none` when the scope did not ask; the stream itself keeps listening.
    fileprivate static func describe(_ receipt: RightyoDismissReceipt, playback: String) -> String {
        "reason=\(receipt.reason) scope=\(receipt.scope.joined(separator: "+")) withdrawn=\(receipt.withdrawn)"
            + " delivered=\(receipt.alreadyDelivered) playback=\(playback)"
    }

    /// Rule names only: every error reaching here is a content-free case.
    fileprivate static func describe(_ error: any Error) -> String {
        switch error {
        case let error as RightyoChildError: "child \(error)"
        case let error as RightyoPrivacyRefusal: "privacy \(error)"
        case let error as RightyoInputError: "input \(error)"
        case let error as LocalDispatchRefusal: "dispatch \(error.rawValue)"
        case let error as LocalReplyRefusal: "dispatch \(error.rawValue)"
        default: "failed"
        }
    }

    func emit(_ event: String, connection: UUID? = nil, detail: String?) {
        log(WebSocketListenerEvent(event: event, sessionID: connection, detail: detail))
    }
}

extension AmbientRightyoRouter {
    private enum ReloadClaim {
        case refused(AmbientReloadOutcome)
        case claimed(old: Active, connection: UUID, listener: WebSocketListener)
    }

    /// `haild ambient reload` (#405): a fresh child for the active stream, with the current install and config, on the
    /// same connection, target and binding. The phone is not told: its stream id stays valid at the gate, and its audio
    /// goes to the new child from the swap on (a second or so of speech around it may be lost). The child is built
    /// outside the lock and swapped in only if the same stream and child are still active; a refused launch keeps the
    /// old child. The replaced child gets EOF and the short forced-stop graces (#366); its run is never cancelled, so a
    /// dispatch in flight finishes typing, and its end is logged only. It only re-arms listening already on.
    public func reload() async -> AmbientReloadOutcome {
        let claim = state.withLock { state -> ReloadClaim in
            if state.shuttingDown { return .refused(.stopping) }
            guard let active = state.active, let run = state.runs[active.run] else { return .refused(.idle) }
            // Its child has already ended; the stream is ending with it, and its end event must stay the last one.
            guard !run.ending else { return .refused(.busy) }
            guard let listener = state.listener?.value else { return .refused(.stopping) }
            // A start making room, another reload, or no free child slot: try again shortly.
            guard !state.reloading, state.queue.isEmpty, !state.working, !Self.full(state) else {
                return .refused(.busy)
            }
            state.reloading = true
            return .claimed(old: active, connection: run.connection, listener: listener)
        }
        guard case .claimed(let old, let connection, let listener) = claim else {
            if case .refused(let outcome) = claim { return outcome }
            return .busy
        }
        defer { state.withLock { $0.reloading = false } }
        let pipeline: RightyoAmbientPipeline
        do {
            pipeline = try makePipeline(connection: connection, stream: old.stream,
                                        destination: Destination(target: old.target, binding: old.binding,
                                                                 policyGeneration: old.policyGeneration),
                                        selection: old.selection, listener: listener)
        } catch {
            let reason = Self.describe(error)
            emit("ambient_reload_refused", detail: reason)
            return .refused(reason)
        }
        let outcome = swap(old, for: pipeline, connection: connection)
        guard outcome == .reloaded else {
            // Awaited, so the reload answers only once this child is reaped. Shutdown's drain does not wait for it
            // (it was never a run); a daemon exit closes its input anyway.
            await pipeline.stop(grace: Self.forcedStopGrace)
            return outcome
        }
        retire(old.run, grace: Self.forcedStopGrace)
        return .reloaded
    }

    /// Swaps `pipeline` in under one lock, only if `old` is still the active child and a slot is still free.
    private func swap(_ old: Active, for pipeline: RightyoAmbientPipeline, connection: UUID) -> AmbientReloadOutcome {
        let outcome = state.withLock { state -> AmbientReloadOutcome in
            if state.shuttingDown { return .stopping }
            guard let active = state.active else { return .idle }
            // The stream ended, moved or failed meanwhile; this child is not wanted.
            guard active.stream == old.stream, active.pipeline === old.pipeline, !Self.full(state),
                  state.runs[old.run]?.ending == false else { return .busy }
            state.runs[old.run]?.replaced = true
            // Retired in the same lock, so a take-over start in the meantime finds it as a victim to force out.
            state.retirements += 1
            state.runs[old.run]?.retiredAt = state.retirements
            let id = register(pipeline, stream: old.stream, connection: connection, target: old.target,
                              reload: true, selection: old.selection, in: &state)
            state.active = Active(stream: old.stream, startID: old.startID, run: id, pipeline: pipeline,
                                  since: old.since, selection: old.selection, target: old.target, binding: old.binding,
                                  policyGeneration: old.policyGeneration)
            return .reloaded
        }
        if outcome == .reloaded { taskProgressOwnerChanged() }
        return outcome
    }

    /// Ids, times and counts only (#405). `installedAt` is the configured executable's (symlink-resolved) mtime.
    public func status() -> AmbientRouterStatus {
        let installed = try? FileManager.default.attributesOfItem(
            atPath: configuration.executable.resolvingSymlinksInPath().path)[.modificationDate] as? Date
        return state.withLock { state in
            var status = AmbientRouterStatus(target: configuration.target, installedAt: installed,
                                             liveChildren: state.runs.values.filter { !$0.reaped }.count)
            if let active = state.active, let run = state.runs[active.run] {
                status.target = active.target
                (status.connection, status.streamSince, status.childSince) = (run.connection, active.since, run.since)
            }
            return status
        }
    }
}

/// The pipeline's delivery step: the listener's own in-process dispatch for the streaming peer.
struct AmbientListenerDispatcher: RightyoAmbientDispatching {
    let listener: WebSocketListener
    let audit: AuditLog?
    /// The selection generation the stream opened on (#636); every request it dispatches is pinned to it.
    let selection: UUID?
    /// The stream's own target (#636). A request its consumer routed to another target is dispatched bound to that
    /// route from this target; nil binds none.
    let streamTarget: String?
    let refusalNotices: AmbientRefusalNotices?
    let binding: String?
    let policyGeneration: TargetPolicyGeneration?
    let bindingChanged: (@Sendable () async -> Void)?

    init(listener: WebSocketListener, audit: AuditLog?, selection: UUID? = nil, streamTarget: String? = nil,
         refusalNotices: AmbientRefusalNotices? = nil, binding: String? = nil,
         policyGeneration: TargetPolicyGeneration? = nil, bindingChanged: (@Sendable () async -> Void)? = nil) {
        (self.listener, self.audit, self.selection) = (listener, audit, selection)
        (self.streamTarget, self.refusalNotices) = (streamTarget, refusalNotices)
        (self.binding, self.policyGeneration) = (binding, policyGeneration)
        self.bindingChanged = bindingChanged
    }

    func dispatch(_ request: LocalDispatchRequest) async throws -> UUID? {
        try await dispatch(request, routed: false)
    }

    /// The reply reference (#230) is written first, so the fail-closed audit record carries the final prompt size.
    /// Only a `routed` request to a target other than the stream's is bound as a voice route, and is recorded as
    /// `ambient-dispatch-routed` (still content-free); any other request to another target binds nothing, so the
    /// session refuses it.
    func dispatch(_ request: LocalDispatchRequest, routed: Bool) async throws -> UUID? {
        let (prepared, reference) = await listener.referenceAmbient(request)
        let from = streamTarget.flatMap { routed && $0 != prepared.target ? $0 : nil }
        if from == nil, let binding, prepared.binding != binding {
            await bindingChanged?()
            throw LocalDispatchRefusal.bindingMismatch
        }
        if let audit {
            do {
                _ = try await audit.record(.pushed(tool: from == nil ? "ambient-dispatch" : "ambient-dispatch-routed",
                                                   target: prepared.target, bytes: prepared.text.utf8.count))
            } catch { throw LocalReplyRefusal.auditFailure }
        }
        let change = AmbientBindingChange()
        do {
            let retained = RetainedDeliveryStages(generation: from == nil ? policyGeneration : nil)
            return try await AmbientBindingChange.$current.withValue(change) {
                try await HostSession.$ambientDeliveryStages.withValue(retained) {
                    try await listener.dispatchAmbient(prepared, reference: reference, selection: selection,
                                                       routedFrom: from)
                }
            }
        } catch let refusal as LocalDispatchRefusal {
            if refusal == .bindingMismatch, from == nil, change.isLiveChange { await bindingChanged?() }
            if case .blockedByDialog = refusal {
                let name: String
                if let routedName = listener.authorizer.voiceRoutes?.route(for: prepared.target)?.name {
                    name = routedName
                } else {
                    name = (try? await listener.host.targets().first { $0.id == prepared.target }?.name) ?? "the target"
                }
                refusalNotices?.dialogTarget(name)
            }
            throw refusal
        }
    }
}
extension AmbientRightyoRouter {
    /// The active run's connection, unless ownership may already have moved (#230): a newer stream has started, or
    /// a start or end still waits for the worker (a take-over making room, a reload). Then nobody, so the reply is
    /// refused rather than sent to a device that has just lost ambient listening.
    static func ambientOwner(stream: UUID?, connection: UUID?, newestStart: UUID?,
                             queued: [AmbientAudioEvent]) -> UUID? {
        guard let stream, stream == newestStart else { return nil }
        let ownershipPending = queued.contains { event in
            if case .segment = event { return false }
            return true
        }
        return ownershipPending ? nil : connection
    }
}

/// Where a restored mode came from (MM-E): a park, with its device's claims, or a live connection still holding it
/// (haild has no keepalive, so a dropped phone's old connection can outlive its reconnect).
enum RestoreSource: Sendable {
    case park(AmbientPeerDevice?)
    case live
    var token: String { if case .park = self { "park" } else { "live" } }

    /// The claims to match: the park's, or the live holder's own, read now (nil once it is gone: no match).
    func device(of holder: UUID, listener: WebSocketListener?) async -> AmbientPeerDevice? {
        if case .park(let device) = self { return device }
        return await listener?.ambientPeerDevice(connection: holder)
    }
}

/// One real meeting change for MM-C (#735 meeting mode restore (MM-E)), in change order. `reason` is `voice`,
/// `timeout`, `media`, `privacy`, `connection`, `moved` (carried to a newer connection's start), `superseded` (a stale
/// holder that lost to a later-armed mode at a start), `resumed` (a restore on the same Hello name and known class, of
/// a meeting that recorded there) or `resumed_unrecorded` (any other: the gate is up, nothing is recorded). On an
/// on-change `recording` is the meeting's stored state, and says whether MM-C records the segment, linked by
/// `meetingID`. It is always false for an off.
public struct MeetingChange: Sendable, Equatable {
    public let connection: UUID
    public let on: Bool
    public let profile: MeetingProfile
    public let reason: String
    public let meetingID: UUID
    public let recording: Bool
}

/// A connection's media mode timeout (#551): the token an expiry must still match, and the task to cancel; and its
/// absolute end (MM-E), fixed when armed, which a restore keeps.
struct AmbientMediaTimer {
    let token: UUID
    let timer: Task<Void, Never>
    let expiresAt: Date
    let armed: Int
}

/// Media mode (#551), kept apart from the router's body for the type-length limit.
extension AmbientRightyoRouter {
    /// Three hours: a film or a few episodes, and media mode never outlasts an evening unnoticed.
    public static let defaultMediaTimeout: TimeInterval = 3 * 3600

    /// The owner's spoken media mode (#551): set for every child of `connection` at once, then confirmed with a
    /// `confirm-media-on/` or `confirm-media-off/` clip when there is one, in the order said. A change no child
    /// took (an older RightyO or a full pipe) is not confirmed, so the owner never hears a mode that is not in force.
    /// The clip waits for the change's `media_mode` notice to be sent (#886), so the device is told before it hears
    /// it: "Media mode on." never plays while the app still shows media mode off. Logs tokens only.
    /// While private (#735) a media-mode entry is refused, and the owner hears `confirm-privacy-status/` instead, but
    /// only once privacy was announced (6362119223): it is queued on the privacy chain, behind its entries, and decided
    /// when it plays, as a status is; unannounced, it is silent and the entry's own clip answers.
    func voiceMedia(
        on connection: UUID, target: String, listener: WebSocketListener
    ) -> @Sendable (Bool) -> Void {
        let chain = SerialTaskChain()
        return { [weak self, weak listener] on in
            let (reported, notice) = self?.switchMedia(on, connection: connection, reason: "voice") ?? (0, nil)
            if on, reported == 0, self?.duckMode(connection: connection) == true {
                self?.enqueuePrivacyClip(connection) { _ in { [weak self, weak listener] in
                    guard let self else { return }
                    var confirm = "unreported"
                    if privacyHeardOn(connection: connection) {
                        confirm = await confirmVoiceMute(AmbientStopConfirmation.privacyStatus, on: connection,
                                                         target: target, listener: listener)
                    }
                    emit("ambient_media_confirmed", connection: connection, detail: "on=true confirm=\(confirm)")
                } }
                return
            }
            chain.enqueue { [weak self, weak listener] in
                var confirm = "unreported"
                if reported > 0 {
                    await notice?.value
                    let persona = on ? AmbientStopConfirmation.mediaOn : AmbientStopConfirmation.mediaOff
                    confirm = await self?.confirmVoiceMute(persona, on: connection, target: target,
                                                           listener: listener) ?? "none"
                }
                self?.emit("ambient_media_confirmed", connection: connection, detail: "on=\(on) confirm=\(confirm)")
            }
        }
    }

    /// The owner's note to an allowlisted destination (#552): its handler saves it, and only once it has does the
    /// device that said it hear a `confirm-saved/` clip; a failure plays `confirm-not-saved/`. One at a time per run
    /// (as the mute's chain), in the order said. A note still running when haild exits leaves its input file, which
    /// the next start sweeps. Logs the destination key, outcome, byte count and clip token; never the words.
    fileprivate func voiceNote(
        on connection: UUID, target: String, listener: WebSocketListener
    ) -> @Sendable (String, VoiceDestinations.Destination, String) -> Void {
        let chain = SerialTaskChain()
        return { [weak self, weak listener] destinationKey, destination, text in
            chain.enqueue { [weak self, weak listener] in
                guard let self else { return }
                let outcome = await configuration.notes.run(destination, text: text)
                let persona = outcome == "saved" ? AmbientStopConfirmation.saved : AmbientStopConfirmation.notSaved
                let confirm = await confirmVoiceMute(persona, on: connection, target: target, listener: listener)
                let detail = "destination=\(destinationKey) outcome=\(outcome) bytes=\(text.utf8.count)"
                emit("ambient_voice_note", connection: connection, detail: "\(detail) confirm=\(confirm)")
            }
        }
    }

    /// An ambient request the owner addressed to a voice route that did not take it (#636, slice 5c): the device that
    /// said it is told, with one refusal line (`voice_route_refused`, sent only to a device that takes request
    /// refusals) and one `confirm-not-sent/` clip, in the order said (`tellNotSent`). Logs the reason and both outcomes
    /// as tokens; never the route's name or the words.
    fileprivate func voiceRouteRefused(
        on connection: UUID, target: String, listener: WebSocketListener, notices: AmbientRefusalNotices
    ) -> @Sendable (RightyoVoiceRouting.Refusal) -> Void {
        return { [weak self, weak listener] refusal in
            let acknowledged = notices.acknowledgement
            notices.chain.enqueue { [weak self, weak listener] in
                guard let self else { return }
                let (shown, confirm) = await tellNotSent((refusal.message, target), after: acknowledged, on: connection,
                                                         listener: listener)
                emit("ambient_voice_route_refused", connection: connection,
                     detail: "\(refusal.token) shown=\(shown) confirm=\(confirm)")
            }
        }
    }

    /// Per-request delivery refusals, through the existing heard-turn and ordered, privacy-held notice path.
    /// Capture sanitized rule tokens before the next request resets the per-run evidence. Never log text or turn ids.
    func deliveryRefused(
        on connection: UUID, target: String, listener: WebSocketListener, notices: AmbientRefusalNotices
    ) -> @Sendable (UUID?, LocalDispatchRefusal) -> Task<Void, Never> {
        return { [weak self, weak listener] request, refusal in
            let acknowledged = notices.acknowledgement
            let line: String, persona: String, event: String, token: String
            let playNotSent: Bool
            if case .blockedByDialog(let block, let earlier) = refusal {
                let notice = DialogDeliveryNotice(block: block, earlierDelivered: earlier)
                line = notice.message(target: notices.takeDialogTarget() ?? "the target")
                playNotSent = notice.untouched
                persona = AmbientStopConfirmation.notSent
                event = "ambient_delivery_refused"
                token = "reason=\(refusal.rawValue)"
            } else {
                playNotSent = refusal != .bindingMismatch
                ((line, persona), (event, token)) = Self.deliveryRefusalMessage(refusal)
            }
            return notices.chain.queued { [weak self, weak listener] in
                defer { AmbientSessionChangeWait.current?.finish() }
                guard let self else { return }
                let (shown, confirm) = await tellNotSent((line, target), after: acknowledged, on: connection,
                                                       listener: listener,
                                                       request: request, persona: persona, playNotSent: playNotSent)
                emit(event, connection: connection, detail: "\(token) shown=\(shown) confirm=\(confirm)")
            }
        }
    }

    private static func deliveryRefusalMessage(
        _ refusal: LocalDispatchRefusal
    ) -> ((String, String), (String, String)) {
        switch refusal {
        case .bindingMismatch:
            return ((AmbientSessionChange.notice, AmbientStopConfirmation.notSent),
                    ("ambient_delivery_refused", "reason=bindingMismatch"))
        case .confirmationRequired:
            return (("request requires confirmation at the Mac; nothing was sent",
                     AmbientStopConfirmation.needsConfirmation),
                    ("ambient_request_refused",
                     "reason=confirmation_required rules=\(RightyoGuardRefusal.current?.ruleTokens ?? "none")"))
        case .capacityExceeded:
            return (("request capacity reached; nothing was sent", AmbientStopConfirmation.notSent),
                    ("ambient_request_refused", "reason=capacity_exceeded rules=none"))
        default:
            return ((HostDeliveryOutcome.inputPendingReason, AmbientStopConfirmation.notSent),
                    ("ambient_delivery_refused", "reason=\(refusal.rawValue)"))
        }
    }

    /// Tells the device about a refused request on its child's one notice chain:
    /// after `acknowledgement`, the latest acknowledgement when the refusal came (an un-routed request is acknowledged
    /// before it is typed, so the speaker hears the acknowledgement first), the refusal line, then an eligible clip.
    /// Returns the line's and the clip's outcome tokens. A connection already gone (`no_connection`) gets no clip.
    private func tellNotSent(
        _ notice: (line: String, target: String), after acknowledgement: Task<Void, Never>?, on connection: UUID,
        listener: WebSocketListener?,
        request: UUID? = nil, persona: String = AmbientStopConfirmation.notSent, playNotSent: Bool = true
    ) async -> (shown: String, confirm: String) {
        let (line, target) = notice
        await acknowledgement?.value
        guard AmbientSessionChangeWait.current?.isOpen != false else { return ("expired", "suppressed_effects") }
        let shown = await listener?.showRouteRefusal(line, target: target, connection: connection,
                                                      request: request)
            ?? "no_connection"
        guard shown != "no_connection" else { return (shown, shown) }
        guard playNotSent else { return (shown, "suppressed_effects") }
        return (shown, await confirmNotSent(on: connection, target: target, listener: listener, persona: persona))
    }

    /// "Nothing was sent." unless the connection is private (#894, Jarvis: privacy wins). Queued on the connection's
    /// privacy clip chain, so it can never follow a "Privacy on." decided before it. Privacy (`duck`, its name)
    /// is read when it is queued and again just before it plays: `suppressed_privacy` if on at either. A privacy
    /// decision landing after that last check is caught by the connection's privacy reply hold (#913), which the entry
    /// sets with the decision and the clip's enqueue checks once, under the hold's own lock, for all its frames: none
    /// is sent once privacy is decided, also `suppressed_privacy`. A connection already marked torn down gets no clip
    /// and no chain: `no_connection`.
    /// One whose teardown lands before the chain is taken (its mark already pruned) gets a chain; once the clip has
    /// run, a connection with no peer left has that entry dropped, as `stop(connection:)` does, so none is left behind.
    /// A connection id never comes back, so no live connection loses its chain or a clip.
    private func confirmNotSent(
        on connection: UUID, target: String, listener: WebSocketListener?, persona: String
    ) async -> String {
        let outcome = Mutex("no_connection")
        let piece = state.withLock { state -> Task<Void, Never>? in
            guard !state.closed.contains(connection) else { return nil }
            let queuedPrivate = state.duck[connection] != nil
            return Self.clipChain(connection, in: &state).queued { [weak self, weak listener] in
                guard let self else { return }
                guard !queuedPrivate, !duckMode(connection: connection) else {
                    return outcome.withLock { $0 = "suppressed_privacy" }
                }
                await configuration.notSentPlaying?(connection)
                let confirm = await confirmVoiceMute(persona, on: connection, target: target,
                                                     listener: listener, heldWhilePrivate: true)
                outcome.withLock { $0 = confirm }
            }
        }
        guard let piece else { return outcome.withLock { $0 } }
        configuration.notSentQueued?(connection)
        await piece.value
        if await listener?.ambientPeerDevice(connection: connection) == nil {
            state.withLock { $0.privacyClips[connection] = nil }
        }
        return outcome.withLock { $0 }
    }

    /// Turns media mode on or off for `connection` and tells its children; returns how many took it. On (re)arms the
    /// timeout and any change cancels the one before; `expected`, when given, makes this an expiry that applies only
    /// while that timeout is still the current one. The children are written under the lock (a write never blocks),
    /// so a child `register` adds at the same moment either is written here or sees the new state. Privacy refuses
    /// entry; entering media ends meeting mode (#735 meeting mode (rightyo#227)) without dropping the child's gate.
    @discardableResult
    func setMedia(_ on: Bool, connection: UUID, reason: String, expected: UUID? = nil) -> Int {
        switchMedia(on, connection: connection, reason: reason, expected: expected).reported
    }

    /// `setMedia`, also returning the change's device notice on `mediaNotices` (#886), done once it is sent; nil when
    /// nothing changed or no notice was queued.
    func switchMedia(_ on: Bool, connection: UUID, reason: String, expected: UUID? = nil) -> MediaChange {
        let changed = state.withLock { state -> (media: MediaChange, refused: String?)? in
            if let expected, state.media[connection]?.token != expected { return nil }
            if on, let refused = Self.entryRefusal(connection, in: state) { return ((0, nil), refused) }
            // The owner's latest word wins daemon-wide (MM-E): off clears a parked media mode, on a parked meeting.
            if reason == "voice" {
                discardParked(meeting: on, media: !on, reason: on ? "superseded" : "off", in: &state)
            }
            return (changeMedia(on, connection: connection, reason: reason, in: &state), nil)
        }
        guard let changed else { return (0, nil) }
        if let refused = changed.refused {
            emit("ambient_media", connection: connection,
                 detail: "on=true reason=\(reason) reported=0 refused=\(refused)")
            return (0, nil)
        }
        let reported = changed.media.reported
        emit("ambient_media", connection: connection, detail: "on=\(on) reason=\(reason) reported=\(reported)")
        return changed.media
    }

    /// Drops each torn-down connection no child can still speak for (#735 meeting mode review round 4): none of its
    /// runs is left, none of its starts is queued, and the worker is not making a child (it prunes again when idle).
    /// An inline start runs on the gate's actor, which `stop(connection:)` follows, so it has registered by then. The
    /// set stays bounded by the children still running and the starts still in flight.
    static func pruneClosed(in state: inout State) {
        guard !state.working else { return }
        state.closed = state.closed.filter { connection in
            state.runs.values.contains { $0.connection == connection } || state.queue.contains {
                if case .started(_, connection, _) = $0 { true } else { false }
            }
        }
    }

    /// Why a media or meeting entry is refused, as a log token, or nil when it may go ahead. Torn down (`closed`,
    /// #735 meeting mode review round 1): a late entry from a retiring child installs no timer, writes nothing and
    /// plays nothing. Privacy wins (#735, Mick round 2): while private, an entry from any source is refused, and
    /// nothing changes or is queued; neither mode ever ends privacy.
    static func entryRefusal(_ connection: UUID, in state: State) -> String? {
        if state.closed.contains(connection) { return "closed" }
        return state.duck[connection] != nil ? "private" : nil
    }

    /// Turns duck mode on or off for `connection` (#735), as `setMedia` does, and returns how many children took it.
    /// Only a child whose RightyO advertised duck mode takes it; when none does (an older RightyO) duck mode is not
    /// entered at all, nothing else changes, and the caller tells the owner. An entry no child took while duck mode is
    /// already on (a reloaded child not started yet) leaves it on, same timeout. Duck mode taken leaves media mode.
    @discardableResult
    func setDuck(_ on: Bool, connection: UUID, reason: String, expected: UUID? = nil) -> Int {
        setDuck(on, connection: connection, reason: reason) { expected == nil || $0 == expected } ?? 0
    }

    /// `setDuck`, only while `connection`'s privacy arming (its token, nil while off) still passes `armed`, checked
    /// under the lock that changes it (#735 S-6). Nil when it does not: nothing changes, is logged, written or sent.
    func setDuck(_ on: Bool, connection: UUID, reason: String, whileArming armed: (UUID?) -> Bool) -> Int? {
        switchDuck(on, connection: connection, reason: reason, whileArming: armed, announced: false)?.reported
    }

    /// `setDuck`, which also opens a privacy entry (#735 S-8 HS-C round 2) for an on that a child took or that found
    /// privacy already on, under the same lock: the caller must announce it (`announceEntry`), which closes it. With
    /// `announced` false (round 3: `setDuck`, which announces nothing) no entry is opened, so none is left open.
    /// `clip` (round 4) builds the work that says it, queued on the connection's clip chain under this same lock, so
    /// the chain's order is the order decided (a voice off and a device on racing can never swap their clips). The clip
    /// waits there for the change's device notice to be sent (#875), so the device is told before it hears the clip:
    /// "Recording again." never plays while the app still shows private.
    func switchDuck(_ on: Bool, connection: UUID, reason: String, whileArming armed: (UUID?) -> Bool,
                    announced: Bool = true,
                    clip: (AmbientPrivacyEntry) -> (@Sendable () async -> Void)? = { _ in nil })
    -> AmbientPrivacyEntry? {
        let decided = state.withLock { state -> (DuckChange, AmbientPrivacyEntry)? in
            guard armed(state.duck[connection]?.token) else { return nil }
            // The owner's own action here supersedes a provisional stale verdict (#941).
            state.staleCleared[connection] = nil
            let wasOn = state.duck[connection] != nil
            let duck = changeDuck(on, connection: connection, reason: reason, in: &state)
            let reported = duck?.reported
            let entry = announced && on && (wasOn || reported != nil)
                ? openPrivacyEntry(connection, wasOn: wasOn, in: &state) : nil
            // An off withdraws every entry still open (round 3): each closes in silence, and never inherits a timeout.
            if !on, reported != nil { state.privacy[connection, default: .init()].withdrawAll() }
            // The owner's own off clears parked privacy daemon-wide (#941), as the owner's off does a parked mode, and
            // ends it on the same device's stale connections.
            if !on, wasOn, reported != nil, reason == "voice" || reason == "device" {
                ownerOff(connection, reason: reason, in: &state)
            }
            var change = DuckChange(duck: reported ?? 0, media: nil, still: reported == nil && wasOn, wasOn: wasOn,
                                    entry: entry)
            if reported != nil, on, state.media[connection] != nil {
                change.media = changeMedia(false, connection: connection, reason: "voice", in: &state).reported
            }
            if reported != nil, on {
                endMeeting(connection: connection, reason: "privacy", in: &state)
                // Privacy taken on any connection ends every mode daemon-wide, held or parked (MM-E): privacy wins.
                endEveryMode(reason: "privacy", except: connection, in: &state)
            }
            let switched = AmbientPrivacyEntry(reported: change.duck, entry: entry, wasOn: wasOn,
                                               on: state.duck[connection] != nil)
            if let work = clip(switched) {
                let notice = duck?.notice
                Self.clipChain(connection, in: &state).enqueue {
                    await notice?.value
                    await work()
                }
            }
            return (change, switched)
        }
        guard let (changed, switched) = decided else { return nil }
        let refused = !on || changed.duck > 0 ? "" : changed.still ? " still_on" : " refused=unsupported"
        emit("ambient_duck", connection: connection,
             detail: "on=\(on) reason=\(reason) reported=\(changed.duck)\(refused)")
        if let media = changed.media {
            emit("ambient_media", connection: connection, detail: "on=false reason=voice reported=\(media)")
        }
        return switched
    }

    /// Opens the next privacy entry on every child of `connection`, under the caller's lock.
    private func openPrivacyEntry(_ connection: UUID, wasOn: Bool, in state: inout State) -> Int {
        state.privacy[connection, default: .init()].open(on: Self.children(of: connection, in: state), wasOn: wasOn,
                                                         at: privacyNow)
    }

    /// One media mode change (#886): how many children took it, and its device notice's place on `mediaNotices`, done
    /// once it is sent; nil when no notice was queued (an on no child took).
    typealias MediaChange = (reported: Int, notice: Task<Void, Never>?)

    /// Media mode's change under the caller's lock: the timeout, the children, then the device notice, queued under the
    /// same lock so a timeout's off and a spoken on reach the device in the order the mode changed. How many took it,
    /// and the notice's task, which a confirmation clip awaits so the device is told first (#886).
    func changeMedia(_ on: Bool, connection: UUID, reason: String, in state: inout State) -> MediaChange {
        let token = UUID(), timeout = configuration.mediaTimeout
        let expiresAt = configuration.now().addingTimeInterval(timeout)
        state.media.removeValue(forKey: connection)?.timer.cancel()
        if on {
            state.media[connection] = AmbientMediaTimer(
                token: token, timer: mediaTimeoutTask(connection: connection, token: token, after: timeout),
                expiresAt: expiresAt, armed: Self.arm(&state))
        }
        if on { endMeeting(connection: connection, reason: "media", report: false, in: &state) }
        let reported = reportModes(connection: connection, in: state)
        // The device sees on only once a child took it, so it never shows a mode not in force; off always (#612).
        guard !on || reported > 0 else { return (reported, nil) }
        let expires = on ? Int64(expiresAt.timeIntervalSince1970 * 1_000) : nil
        let listener = state.listener?.value
        let notice = mediaNotices.queued { [weak self, weak listener] in
            let sent = await listener?.showMediaMode(on, reason: reason, expires: expires, connection: connection)
            self?.emit("ambient_media_device", connection: connection,
                       detail: "on=\(on) device=\(sent ?? "no_connection")")
        }
        return (reported, notice)
    }

    /// Whole seconds from `now` to `expiry`, never negative (MM-E).
    static func seconds(_ expiry: Date, _ now: Date) -> Int { max(0, Int(expiry.timeIntervalSince(now))) }

    /// The next arming order (MM-E), under the caller's lock.
    static func arm(_ state: inout State) -> Int {
        state.armings += 1
        return state.armings
    }

    /// Re-arms a media mode (MM-E) with the time left to its original expiry. No clip (media's are not installed); the
    /// device is shown it once a child took it, with that expiry. The claims are matched for the log only.
    func restore(_ media: ParkedMedia, source: RestoreSource, connection: UUID, now: Date, in state: inout State) {
        let token = UUID(), remaining = media.expiresAt.timeIntervalSince(now)
        state.media[connection] = AmbientMediaTimer(
            token: token, timer: mediaTimeoutTask(connection: connection, token: token, after: remaining),
            expiresAt: media.expiresAt, armed: media.armed)
        let reported = reportModes(connection: connection, in: state)
        let (listener, seconds, from) = (state.listener?.value, Self.seconds(media.expiresAt, now), media.connection)
        let expires = Int64(media.expiresAt.timeIntervalSince1970 * 1_000)
        mediaNotices.enqueue { [weak self, weak listener] in
            let here = await listener?.ambientPeerDevice(connection: connection)
            let match = AmbientPeerDevice.matches(here, await source.device(of: from, listener: listener))
            self?.emit("media_restored", connection: connection, detail: "source=\(source.token) from=\(from) "
                + "to=\(connection) device_match=\(match) remaining=\(seconds) reported=\(reported)")
            guard reported > 0 else { return }
            let sent = await listener?.showMediaMode(true, reason: "resumed", expires: expires, connection: connection)
            self?.emit("ambient_media_device", connection: connection,
                       detail: "on=true device=\(sent ?? "no_connection")")
        }
    }

    /// Ends every other stale holder's meeting or media mode and the park, under the caller's lock (review round 2): a
    /// privacy entry taken anywhere, or a private start, ends them daemon-wide, with no clip. A connection with a child
    /// still listening is live, not stale, and keeps its mode and its gate (review round 3): ending it there would only
    /// make a listener that is not private louder.
    func endEveryMode(reason: String, except connection: UUID, in state: inout State) {
        Set(state.meeting.keys).union(state.media.keys).subtracting([connection])
            .filter { Self.listening($0, in: state).isEmpty }
            .forEach { endHeld($0, reason: reason, in: &state) }
        discardParked(meeting: true, media: true, reason: reason, in: &state)
    }

    /// Ends a holder's mode quietly: `moved` (to `connection`, which takes it), `superseded` or `privacy`. No clip and
    /// no write to its old children (they stay gated); its device is told media mode is off; its later teardown parks
    /// nothing.
    func endHeld(_ holder: UUID, reason: String, to connection: UUID? = nil, in state: inout State) {
        let (event, target) = connection.map { ("ambient_mode_moved", " to=\($0)") } ?? ("ambient_mode_ended", "")
        let because = connection == nil ? "reason=\(reason) " : ""
        if let meeting = state.meeting[holder] {
            logLater(event, connection: connection ?? holder,
                     detail: "\(because)mode=meeting from=\(holder)\(target) meeting=\(meeting.meetingID)")
            endMeeting(connection: holder, reason: reason, report: false, in: &state)
        }
        if let media = state.media.removeValue(forKey: holder) {
            media.timer.cancel()
            logLater(event, connection: connection ?? holder, detail: "\(because)mode=media from=\(holder)\(target)")
            let listener = state.listener?.value
            mediaNotices.enqueue { [weak self, weak listener] in
                let sent = await listener?.showMediaMode(false, reason: reason, expires: nil, connection: holder)
                self?.emit("ambient_media_device", connection: holder,
                           detail: "on=false device=\(sent ?? "no_connection")")
            }
        }
    }

    /// The recording state an on-change reports to MM-C (review round 3): the meeting's stored value at hook time, so
    /// a restore's decision made after a renewal or profile switch still reaches that switch's hook; its own value
    /// once the meeting is gone. Until that decision lands the stored value is false: it errs toward not recording.
    func recorded(_ change: AmbientMeetingChange, connection: UUID) -> Bool {
        state.withLock { state in
            state.meeting[connection].flatMap { $0.meetingID == change.meetingID ? $0.recording : nil }
        } ?? change.recording
    }

    /// The meeting's guarded auto-end, `delay` from now: the full timeout, or what a restore has left (MM-E).
    func meetingTimeoutTask(connection: UUID, token: UUID, after delay: TimeInterval) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard !Task.isCancelled else { return }
            self?.setMeeting(on: false, connection: connection, reason: "timeout", expected: token)
        }
    }

    /// A log line decided under the state lock, written outside it in the order decided, beside the meeting hooks.
    func logLater(_ event: String, connection: UUID? = nil, detail: String) {
        meetingChanges.enqueue { [weak self] in self?.emit(event, connection: connection, detail: detail) }
    }

    /// Media mode's guarded auto-end, `delay` from now: the full timeout, or what a restore has left (MM-E).
    func mediaTimeoutTask(connection: UUID, token: UUID, after delay: TimeInterval) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard !Task.isCancelled else { return }
            self?.setMedia(false, connection: connection, reason: "timeout", expected: token)
        }
    }

    /// Duck mode's change under the caller's lock, as `changeMedia`; nil when it was to turn on and no child took it,
    /// in which case every child's wish is withdrawn and nothing else changes (the fail-safe for an older RightyO).
    /// Otherwise how many children took it, and the device notice's place on `mediaNotices`, done once it is sent.
    func changeDuck(_ on: Bool, connection: UUID, reason: String,
                    in state: inout State) -> (reported: Int, notice: Task<Void, Never>)? {
        if on { state.revokeClipPrivacy() }
        if !on { state.endPrivatePeriod(connection) }
        let runs = state.runs.values.filter { $0.connection == connection }
        let reported = runs.filter { $0.pipeline.reportDuck(on) }.count
        guard !on || reported > 0 else {
            runs.forEach { _ = $0.pipeline.reportDuck(state.duck[connection] != nil) }
            return nil
        }
        state.duck.removeValue(forKey: connection)?.timer?.cancel()
        // Privacy has no auto-end (Mick, round 2): no timer and no expiry; only the owner's exit ends it.
        if on { state.duck[connection] = AmbientDuckTimer(token: UUID(), timer: nil) }
        let listener = state.listener?.value
        if on {
            holdReplies(connection, listener: listener)
        } else {
            // Released on the same serial queue as the entry's drop, so the drop has finished first and a reply from
            // before the entry cannot slip through a fast entry then exit; skipped if privacy came back meanwhile.
            mediaNotices.enqueue { [weak self, weak listener] in
                guard self?.duckMode(connection: connection) == false else { return }
                listener?.replyHold.set(false, connection: connection)
                self?.emit("ambient_privacy_replies", connection: connection, detail: "released=true")
            }
        }
        let notice = mediaNotices.queued { [weak self, weak listener] in
            let sent = await listener?.showDuckMode(on, reason: reason, expires: nil, connection: connection)
            self?.emit("ambient_duck_device", connection: connection,
                       detail: "on=\(on) device=\(sent ?? "no_connection")")
        }
        return (reported, notice)
    }

    /// From now on the agent's replies to `connection` are refused (S-2c), then its pending ones dropped, under the
    /// caller's lock: a privacy entry's, or a restore's (#941).
    func holdReplies(_ connection: UUID, listener: WebSocketListener?) {
        let stop = listener?.replyAudioQueue.captureStop(connection)
        listener?.replyHold.set(true, connection: connection)
        mediaNotices.enqueue { [weak self, weak listener] in
            let dropped = await listener?.dropPrivateReplies(connection: connection, stop: stop) ?? 0
            self?.emit("ambient_privacy_replies", connection: connection, detail: "dropped=\(dropped)")
        }
    }
}

extension AmbientRightyoRouter {
    /// Reserved for the session-mode auto-stop (#735): `ambient.duckTimeout` and `--ambient-duck-timeout` still set its
    /// length, but privacy never arms it (Mick, round 2).
    func duckTimeoutTask(connection: UUID, token: UUID) -> Task<Void, Never> {
        let timeout = configuration.duckTimeout
        return Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            self?.setDuck(false, connection: connection, reason: "timeout", expected: token)
        }
    }

    /// The children of `connection` that still hear its stream (#735 S-8 HS-C round 2): neither retired by the stream's
    /// end nor swapped out by a reload, nor gone. A draining child hears nothing more, so it never answers for privacy.
    func listeningPipelines(connection: UUID) -> [RightyoAmbientPipeline] {
        state.withLock { Self.listening(connection, in: $0) }
    }

    fileprivate static func listening(_ connection: UUID, in state: State) -> [RightyoAmbientPipeline] {
        state.runs.values.filter { $0.connection == connection && $0.retiredAt == nil }.map(\.pipeline)
    }

    /// Every child of `connection` with its privacy state, retired ones included, for an entry to open on.
    fileprivate static func children(of connection: UUID, in state: State) -> [(RightyoAmbientPipeline,
                                                                                AmbientDuckControl)] {
        state.runs.values.filter { $0.connection == connection }.map { ($0.pipeline, $0.pipeline.privacyControl) }
    }

    /// Now on the privacy ledgers' clock (round 4), in seconds.
    var privacyNow: Double {
        let elapsed = privacyEpoch.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    /// Whether `connection`'s entry `entry` no longer waits on its children: an off withdrew it, a newer entry
    /// supersedes it, or it is closed (round 4).
    func privacyWithdrawn(_ entry: Int, connection: UUID) -> Bool {
        state.withLock { state in
            guard let ledger = state.privacy[connection], let open = ledger.entries[entry] else { return true }
            return open.withdrawn || ledger.last > entry
        }
    }

    /// `connection`'s one chain for privacy clips (#735 S-8 HS-C round 3): entries (voice and device), their stops,
    /// and child refusals, in one total order. Taken under the caller's lock (round 4): the chain's own lock only
    /// creates a task, and is never held while taking the router's, so the order of the two is fixed.
    static func clipChain(_ connection: UUID, in state: inout State) -> SerialTaskChain {
        if let chain = state.privacyClips[connection] { return chain }
        let chain = SerialTaskChain()
        state.privacyClips[connection] = chain
        return chain
    }

    /// Whether `connection` is private as the owner heard it (6362119223): armed, and announced (`heardOn`). Read when
    /// a status clip plays, behind every entry queued before it on the chain, so it reports the decided state. Fails
    /// closed: no ledger (an arming no entry announced) is not heard.
    func privacyHeardOn(connection: UUID) -> Bool {
        state.withLock { $0.duck[connection] != nil && $0.privacy[connection]?.heardOn == true }
    }

    /// Queues the clip `work` builds, using the privacy state, on `connection`'s chain, under the lock that reads it.
    func enqueuePrivacyClip(_ connection: UUID, _ work: (Bool) -> @Sendable () async -> Void) {
        state.withLock { state in
            Self.clipChain(connection, in: &state).enqueue(work(state.duck[connection] != nil))
        }
    }

    /// Registers `pipeline` with `connection`'s privacy entries, under the caller's lock (`register`), opening a
    /// recovery entry, queued on the chain, when it may restore privacy after "unavailable" (round 4).
    fileprivate func registerPrivacy(_ pipeline: RightyoAmbientPipeline, connection: UUID, target: String,
                                     in state: inout State) {
        let on = state.duck[connection] != nil
        guard on || state.privacy[connection] != nil else { return }
        let all = Self.children(of: connection, in: state)
        let recovery = state.privacy[connection, default: .init()].register(pipeline, duck: pipeline.privacyControl,
                                                                            at: privacyNow, on: on, all: all)
        guard let recovery else { return }
        let entry = AmbientPrivacyEntry(reported: 0, entry: recovery, wasOn: true, on: true)
        Self.clipChain(connection, in: &state).enqueue(entryClip(entry, outcome: "on=true reason=recovery",
                                                                 connection: connection, target: target,
                                                                 listener: state.listener?.value))
    }

    /// Closes privacy entry `entry` and decides it in one step under the router's lock (round 3), or says until when
    /// to wait (`AmbientPrivacyLedger.close`): no refusal lands between the answers read and the close, and no child
    /// registers or is swapped out meanwhile. A recovery entry its cap opened (round 5) is queued on the chain in that
    /// same step, after this entry's clip.
    func closePrivacyEntry(
        _ entry: Int, connection: UUID, target: String?
    ) -> (AmbientPrivacyClose<RightyoAmbientPipeline>, ReplyConnectionStopGate.Control?) {
        let (now, bound) = (privacyNow, configuration.privacyBound)
        return state.withLock { state in
            let listening = Set(Self.listening(connection, in: state).map(ObjectIdentifier.init))
            let close = state.privacy[connection]?.close(entry, now: now, bound: bound) {
                listening.contains(ObjectIdentifier($0))
            } ?? .decided(.init(clip: nil, tokens: " withdrawn"))
            if case .decided(let decision) = close, let recovery = decision.recovery {
                let next = AmbientPrivacyEntry(reported: 0, entry: recovery, wasOn: true, on: true)
                Self.clipChain(connection, in: &state).enqueue(entryClip(next, outcome: "on=true reason=recovery",
                                                                         connection: connection, target: target,
                                                                         listener: state.listener?.value))
            }
            let control: ReplyConnectionStopGate.Control?
            if case .decided(let decision) = close, decision.clip != nil, state.listener?.value != nil {
                control = ReplyConnectionStopGate.captureControl(connection)
            } else { control = nil }
            return (close, control)
        }
    }

    /// A refused child's `unavailable` (#822 A), from its privacy state `duck` (held strongly, round 4), or a start
    /// refused while private (`duck` nil): decided by the state rule (`AmbientPrivacyLedger.refusal`) and, when said,
    /// queued on the connection's clip chain, both under the router's lock; otherwise logged as the reason it is not.
    func announceRefusal(_ duck: AmbientDuckControl?, connection: UUID, target: String) {
        let silent = state.withLock { state -> String? in
            let on = state.duck[connection] != nil
            guard on || duck != nil else { return nil }
            let holders = Self.listening(connection, in: state).map(\.privacyControl)
            var ledger = state.privacy[connection] ?? .init()
            let (said, token) = ledger.refusal(of: duck, on: on, holders: holders)
            if on || state.privacy[connection] != nil { state.privacy[connection] = ledger }
            guard said else { return token }
            let listener = state.listener?.value
            Self.clipChain(connection, in: &state).enqueue { [weak self, weak listener] in
                await self?.sayPrivacy(AmbientStopConfirmation.privacyUnavailable, outcome: "unavailable",
                                       connection: connection, target: target, listener: listener)
            }
            return nil
        }
        if let silent { emit("ambient_privacy", connection: connection, detail: silent) }
    }

    /// The work that announces entry `entry` and logs its tokens. A nil target still closes the privacy ledger
    /// and handles refused children, but suppresses the spoken clip.
    func entryClip(_ entry: AmbientPrivacyEntry, outcome: String, connection: UUID, target: String?,
                   listener: WebSocketListener?) -> @Sendable () async -> Void {
        { [weak self, weak listener] in
            guard let self else { return }
            let (clip, tokens) = await announceEntry(entry, connection: connection, target: target, listener: listener)
            await sayPrivacy(clip, outcome: outcome + tokens, connection: connection, target: target,
                listener: listener)
        }
    }

    /// Plays `persona` (nil: none) and logs `ambient_duck_confirmed` with `outcome` and the clip's token.
    func sayPrivacy(_ persona: String?, outcome: String, connection: UUID, target: String?,
                    listener: WebSocketListener?) async {
        var confirm = "unreported"
        if let persona, let target {
            confirm = await confirmVoiceMute(persona, on: connection, target: target, listener: listener)
        }
        emit("ambient_duck_confirmed", connection: connection, detail: "\(outcome) confirm=\(confirm)")
    }

    /// Announces privacy entry `entry` on `connection` (round 3): waits for every child that still hears the stream,
    /// each within its own bound, then closes the entry and reads each child's answer in that one step
    /// (`closePrivacyEntry`). A clip is queued after a reply playing is stopped on the same chain, so the stop never
    /// cuts it. Returns the clip and the log tokens after `on=true`. Runs on the connection's clip chain.
    func announceEntry(_ entry: AmbientPrivacyEntry, connection: UUID, target: String?,
                       listener: WebSocketListener?) async -> (String?, String) {
        guard let number = entry.entry else { return (nil, " withdrawn") }
        let (decision, control) = await decideEntry(number, connection: connection, target: target)
        defer { ReplyConnectionStopGate.complete(control) }
        await ReplyAudioEnqueueTesting.afterPrivacyDecision?()
        for pipeline in decision.refused { await pipeline.killRefused() }
        guard let clip = decision.clip else { return (nil, decision.tokens) }
        // Entry already captured and marked the queue synchronously. A delayed announcement cannot mark again.
        let playback = await listener?.stopReplyPlayback(
            connection: connection, markQueuedAudio: false, requestStop: control
        ) ?? "no_connection"
        return (clip, decision.tokens + " playback=\(playback)")
    }

    private func decideEntry(
        _ entry: Int, connection: UUID, target: String?
    ) async -> (AmbientPrivacyDecision<RightyoAmbientPipeline>, ReplyConnectionStopGate.Control?) {
        while true {
            let (close, control) = closePrivacyEntry(entry, connection: connection, target: target)
            switch close {
            case .decided(let decision): return (decision, control)
            case .wait(let until):
                await waitForPrivacy(entry, connection: connection,
                                     until: privacyEpoch.advanced(by: .milliseconds(Int64(until * 1_000) + 1)))
            }
        }
    }

    /// Until every listening child answered (or an off withdrew the entry), or `deadline`.
    private func waitForPrivacy(_ entry: Int, connection: UUID, until deadline: ContinuousClock.Instant) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.awaitSettled(entry, connection: connection) }
            group.addTask { try? await Task.sleep(until: deadline) }
            defer { group.cancelAll() }
            await group.next()
        }
    }

    /// Waits until every child that still hears `connection`'s stream has answered, again after each answer, so a
    /// child a reload started meanwhile is waited for too; or until an off withdrew `entry`; or cancellation.
    private func awaitSettled(_ entry: Int?, connection: UUID) async {
        while !Task.isCancelled, !(entry.map { privacyWithdrawn($0, connection: connection) } ?? false),
              let next = listeningPipelines(connection: connection).first(where: { $0.privacySettled == nil }) {
            _ = await next.privacyAnswer()
        }
    }

    /// Whether every child that hears `connection`'s stream keeps the privacy wished for, once each answered (tests).
    func privacyKept(connection: UUID) async -> Bool {
        await awaitSettled(nil, connection: connection)
        let pipelines = listeningPipelines(connection: connection)
        return !pipelines.isEmpty && pipelines.allSatisfy { $0.privacySettled == .kept }
    }
}

/// An entry's verdict and announcement (#735 S-8 HS-C), for `AmbientPrivacyLedger.close`.
extension AmbientRightyoRouter {
    /// The entry's clip and log tokens, given its answer, whether it took over a refusal (claimed or carried), and
    /// whether privacy was already on: `confirm-privacy-on/` when kept (`superseded_by_keep` for a refusal it took
    /// over: a listening child still keeps privacy, so nothing changed); nothing when withdrawn (`superseded_by_off`
    /// for a refusal: "Recording again." is the last word); else `confirm-privacy-unavailable/`.
    static func announcement(_ answer: AmbientPrivacyAnswer, claimed: Bool, wasOn: Bool) -> (String?, String) {
        switch answer {
        case .kept:
            return (AmbientStopConfirmation.privacyOn,
                    (wasOn ? " still_on" : "") + (claimed ? " superseded_by_keep" : ""))
        case .withdrawn:
            return (nil, claimed ? " withdrawn claimed superseded_by_off" : " withdrawn")
        default:
            return (AmbientStopConfirmation.privacyUnavailable, " \(answer.token)")
        }
    }

    /// The entry's answer from its children's at the close (round 4, the state rule): withdrawn by an off; `timeout`
    /// when a bound refused one; then a refusal of a listening child; then the listening children, those that ended
    /// dropping out: all kept is `kept` (a refusal of a child that no longer listens changes nothing then); none left
    /// is a refusal it took over (its own reason, or `refused` when carried) or `ended`; else the first not kept.
    static func privacyVerdict(_ answers: [AmbientPrivacyChildAnswer], withdrawn: Bool,
                               carried: Bool = false) -> AmbientPrivacyAnswer {
        if withdrawn { return .withdrawn }
        if answers.contains(where: \.refusedAtBound) { return .timeout }
        let refusal = answers.first { child in
            guard case .refused = child.answer else { return false }
            return child.listening
        }
        if let refusal { return refusal.answer }
        let present = answers.filter { $0.listening && $0.answer != .ended }.map(\.answer)
        if let other = present.first(where: { $0 != .kept }) { return other }
        if !present.isEmpty { return .kept }
        if let claimed = answers.first(where: { $0.claimed }) { return claimed.answer }
        return carried ? .refused(nil) : .ended
    }
}

/// What `setDuck` changed: how many children took duck mode, how many took media mode's end when it left it, and
/// whether an entry no child took found duck mode already on.
private struct DuckChange {
    var duck: Int, media: Int?, still: Bool
    var wasOn = false, entry: Int?
}

/// The privacy state of the child a router closure belongs to, set once its pipeline exists (#822 A). Held strongly
/// (round 4): a refusal said after the pipeline is freed (a deadline task outlives it) still reads whether it was said,
/// and the state holds no pipeline, so nothing is kept alive.
final class AmbientRunMark: Sendable {
    private let held = Mutex<AmbientDuckControl?>(nil)
    private struct Child: Sendable { weak var pipeline: RightyoAmbientPipeline? }
    private let child = Mutex(Child())
    var pipeline: RightyoAmbientPipeline? {
        get { child.withLock { $0.pipeline } }
        set { child.withLock { $0.pipeline = newValue } }
    }

    func set(_ duck: AmbientDuckControl) { held.withLock { $0 = duck } }
    var duck: AmbientDuckControl? { held.withLock { $0 } }
}

/// Per-dispatch evidence preserves the prior terminal refusal for unavailable targets.
final class AmbientBindingChange: Sendable {
    @TaskLocal static var current: AmbientBindingChange?
    private let live = Mutex(true)
    var isLiveChange: Bool { live.withLock { $0 } }
    func unavailable() { live.withLock { $0 = false } }
}

/// One bounded notice attempt. Expiry revokes submission under the same lock used by peer.post, so a
/// chain still waiting on an external acknowledgement cannot post a late notice after the ending.
final class AmbientSessionChangeWait: Sendable {
    @TaskLocal static var current: AmbientSessionChangeWait?
    private struct State {
        var open = true
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())
    private static let deadlines = DispatchQueue(label: "hail.ambient.session-change-deadline")
    private let timeout: TimeInterval

    init(timeout: TimeInterval = AmbientRightyoRouter.sessionChangeNoticeDeadline) { self.timeout = timeout }
    var isOpen: Bool { state.withLock { $0.open } }

    func submit(_ work: () -> Bool) -> Bool {
        state.withLock { $0.open ? work() : false }
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ended = state.withLock { state in
                    guard state.open else { return true }
                    state.waiter = continuation
                    return false
                }
                if ended { continuation.resume() }
                Self.deadlines.asyncAfter(deadline: .now() + timeout) {
                    self.finish()
                }
            }
        } onCancel: { self.finish() }
    }

    func finish() {
        let waiter = state.withLock { state in
            state.open = false
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }
}

/// One child's request refusals share one chain, so they are told in the order said. Each waits for the latest
/// acknowledgement's task as it stood when the refusal came; an eligible not-sent clip follows its acknowledgement.
final class AmbientRefusalNotices: Sendable {
    let chain = SerialTaskChain()
    private let latest = Mutex<Task<Void, Never>?>(nil)
    // The serial consumer finishes each refused request before attempting another dispatch. Capture its spoken
    // destination at the dispatcher, then consume it synchronously with the typed refusal and acknowledgement.
    private let destination = Mutex<String?>(nil)
    func dialogTarget(_ name: String) { destination.withLock { $0 = name } }
    func takeDialogTarget() -> String? {
        destination.withLock { name in
            defer { name = nil }
            return name
        }
    }

    func acknowledging(_ task: Task<Void, Never>) { latest.withLock { $0 = task } }
    var acknowledgement: Task<Void, Never>? { latest.withLock { $0 } }
}

/// Runs the work given to it one piece at a time, in the order given (#404): each piece starts only once the one
/// before has returned. `enqueue` returns at once.
final class SerialTaskChain: Sendable {
    private let last = Mutex<Task<Void, Never>?>(nil)

    func enqueue(_ work: @escaping @Sendable () async -> Void) { _ = queued(work) }

    /// `enqueue`, returning the piece's task: done once the piece, and so every piece before it, has returned (#875).
    func queued(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        last.withLock { last in
            let task = Task { [last] in
                await last?.value
                await work()
            }
            last = task
            return task
        }
    }
}

extension AmbientRightyoRouter {
    /// Route lines are written here, in order, never on the gate's actor (rightyo#164).
    private static let routeLog = DispatchQueue(label: "hail.ambient.input-route")
    /// The route kinds RightyO accepts in `RIGHTYO_INPUT_ROUTE` (rightyo#172); anything else is passed as `other`.
    static let rightyoInputRoutes: Set<String> = [
        "none", "built_in_mic", "built_in_speaker", "built_in_receiver", "headphones", "headset_mic", "line_in",
        "line_out", "bluetooth_a2dp", "bluetooth_hfp", "bluetooth_le", "airplay", "hdmi", "car_audio", "usb_audio",
        "other"
    ]

    /// A device's ambient input route kind (rightyo#164), logged as a token with its connection (the id
    /// `ambient_started` carries too) so a speaker-ID mismatch can be attributed to an input chain and a stream, and
    /// kept for that connection's next child until it disconnects. A route that arrives after its child started is
    /// passed on the next start or reload. Keeping it is a dictionary write; the log line is only enqueued, so the
    /// gate's audio path never waits for the log or the status file.
    public func ambientInputRoute(_ route: String, connection: UUID) {
        state.withLock { $0.inputRoutes[connection] = route }
        Self.routeLog.async { [weak self] in
            self?.emit("ambient_input", connection: connection, detail: "route=\(route)")
        }
    }

    /// The child's opt-ins (rightyo#172): owner-voice events always, and the connection's input route kind when the
    /// device has named one.
    func childEnvironment(for connection: UUID) -> [String: String] {
        var environment = ["RIGHTYO_OWNER_VOICE_EVENTS": "1"]
        if let route = state.withLock({ $0.inputRoutes[connection] }) {
            environment["RIGHTYO_INPUT_ROUTE"] = Self.rightyoInputRoutes.contains(route) ? route : "other"
        }
        return environment
    }

    /// RightyO's owner-voice status for `connection`'s stream (rightyo#164), shown only on that device and only if it
    /// advertised `owner_voice_status`; logged as tokens only.
    /// Sends run one at a time in the order RightyO said them, so a device never sees `recognized` before
    /// `unrecognized`.
    fileprivate func ownerVoice(on connection: UUID, listener: WebSocketListener) -> @Sendable (String) -> Void {
        let chain = SerialTaskChain()
        return { [weak self, weak listener] state in
            chain.enqueue { [weak self, weak listener] in
                let sent = await listener?.showOwnerVoice(state, connection: connection) ?? "no_connection"
                self?.emit("ambient_owner_voice", connection: connection, detail: "state=\(state) device=\(sent)")
            }
        }
    }
}

extension WebSocketListener {
    /// Sends `owner_voice` (rightyo#164) to the connection whose stream it is: `sent`, `unsupported` (it did not
    /// advertise `owner_voice_status`), `failed` or `no_connection`.
    func showOwnerVoice(_ state: String, connection: UUID) async -> String {
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }) else {
            return "no_connection"
        }
        guard let frame = await peer.session.ownerVoiceFrame(state) else { return "unsupported" }
        return await peer.post(frame) ? "sent" : "failed"
    }
}

extension HostSession {
    /// The owner-voice status (rightyo#164) for a ready device that advertised `owner_voice_status`; nil otherwise,
    /// since an older device refuses an unknown command.
    func ownerVoiceFrame(_ state: String) -> Frame? {
        guard case .ready(let version) = self.state, peerCapabilities.contains(OwnerVoice.capability),
              OwnerVoice.state(state) != nil else { return nil }
        return response(.ownerVoice(state: state), version: version)
    }
}

extension WebSocketListener {
    /// Whether `connection`'s peer answers a WebSocket ping within `timeout` (#941): false for no pong in time, a send
    /// error, a connection already gone, or a peer already closing (no ping follows its close frame). Only the
    /// transport hand-off and the pong handler run; nothing waits under a lock. A peer's own stack answers (haild's
    /// `autoReplyPing`, the app's `URLSessionWebSocketTask`).
    func probe(connection: UUID, within timeout: Duration,
               onLatePong: @escaping @Sendable () -> Void = {}) async -> Bool {
        guard let peer = peers.values.first(where: { $0.session.connectionID == connection }),
              await peer.isLive, !stopped, let transport = transports[connection] else { return false }
        let answer = ProbeAnswer(onLatePong: onLatePong)
        return await withCheckedContinuation { continuation in
            answer.set(continuation)
            let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
            metadata.setPongHandler(queue) { answer.resume($0 == nil) }
            let context = NWConnection.ContentContext(identifier: "hail.probe", metadata: [metadata])
            transport.send(content: Data(), contentContext: context, isComplete: true,
                           completion: .contentProcessed { if $0 != nil { answer.resume(false) } })
            answer.time(Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                answer.resume(false)
            })
        }
    }
}

/// A probe's one answer: the first of its pong, its send error or its timeout, which cancels its timer. A pong after
/// the answer was given (a slow peer judged stale) still calls `onLatePong` (#941): the timer only ever decides first.
final class ProbeAnswer: Sendable {
    private struct State {
        var waiter: CheckedContinuation<Bool, Never>?
        var timer: Task<Void, Never>?
        var answered = false
    }
    private let state = Mutex(State())
    private let onLatePong: @Sendable () -> Void
    init(onLatePong: @escaping @Sendable () -> Void) { self.onLatePong = onLatePong }
    func set(_ continuation: CheckedContinuation<Bool, Never>) { state.withLock { $0.waiter = continuation } }
    /// Keeps the timeout's task, cancelled at once if the answer came first.
    func time(_ task: Task<Void, Never>) {
        let answered = state.withLock { state in
            if !state.answered { state.timer = task }
            return state.answered
        }
        if answered { task.cancel() }
    }
    func resume(_ live: Bool) {
        let (waiter, timer, late) = state.withLock { state in
            defer { (state.answered, state.waiter, state.timer) = (true, nil, nil) }
            return (state.waiter, state.timer, state.answered)
        }
        timer?.cancel()
        waiter?.resume(returning: live)
        if late, live { onLatePong() }
    }
}
#endif

extension WebSocketListener {
    /// Prepare the whole confirmation off the router lock, then recheck device-stop authority at the final enqueue.
    func confirmAmbientStop(
        connection: UUID, target: String, clip: AmbientAckClip,
        admit: @Sendable (@Sendable () -> Bool) -> Bool
    ) async -> String {
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }) else {
            return "no_connection"
        }
        guard let frames = await peer.session.acknowledgementFrames(clip, target: target) else { return "not_ready" }
        var tickets: [PreparedWebSocketReply] = []
        for frame in frames {
            guard let ticket = await peer.prepareReplyPublication(
                frame, onLateSuccess: lateEchoObservation(frame)
            ) else {
                return "refused"
            }
            tickets.append(ticket)
        }
        let prepared = tickets
        let suppressed = Mutex(false)
        guard await peer.session.enqueueRequestlessClip(frames, enqueue: {
            let checked = Mutex(false)
            let result = admit {
                checked.withLock { $0 = true }
                return ReplyConnectionStopGate.commit(connection) { prepared.allSatisfy { $0.enqueue() } }
            }
            if !checked.withLock({ $0 }) { suppressed.withLock { $0 = true } }
            return result
        }) else { return suppressed.withLock { $0 } ? "device_stopped" : "refused" }
        for (ticket, frame) in zip(prepared, frames) {
            let result = await ticket.result()
            guard await peer.replySendSucceeded(result) else { return "refused" }
            ambient?.observeReply(frame)
        }
        return "sent"
    }
}

struct VoicePlaybackStopResult {
    let frame: Frame?
    /// Whole-reply ledger entries; capable mute excludes retained requests with audio-only retirement.
    let stopped: [UUID]
    var targets: Set<String>?
    var coalesced = false
}

extension HostSession {
    /// Retire on every report. Only the redundant outbound frame uses the last accepted stop's fixed window.
    func stopReplyPlayback(
        voiceStopAt now: ContinuousClock.Instant?, queue: ReplyAudioQueue? = nil,
        stop: ReplyAudioQueue.Stop? = nil, requestCutoff: UInt64? = nil, preservingRequests: Bool = false
    ) -> VoicePlaybackStopResult {
        guard let now else { return stopReplyPlayback(queue: queue, stop: stop, requestCutoff: requestCutoff,
            preservingRequests: preservingRequests) }
        guard case .ready = state else { return VoicePlaybackStopResult(frame: nil, stopped: []) }
        let previous = acceptedVoiceStop
        let coalesced = previous.map {
            $0.at.duration(to: now) < .seconds(1) && $0.revision == replyFlightRevision
        } ?? false
        let result = stopReplyPlayback(queue: queue, stop: stop, requestCutoff: requestCutoff,
            preservingRequests: preservingRequests)
        // Retirement also writes the ledger; retain its new revision without sliding the accepted timestamp.
        acceptedVoiceStop = (coalesced ? previous?.at ?? now : now, replyFlightRevision)
        return VoicePlaybackStopResult(frame: coalesced ? nil : result.frame,
                                       stopped: result.stopped, targets: result.targets, coalesced: coalesced)
    }
}

extension WebSocketListener {
    /// Membership and the synchronous state mutation share the listener's teardown actor boundary.
    func withLiveConnection<Result: Sendable>(
        connection: UUID, _ body: @Sendable () -> Result
    ) -> Result? {
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }),
              !peer.replyTransport.isRetired else { return nil }
        return body()
    }
}

extension AmbientRightyoRouter {
    private func logVoiceStopIgnore(_ reason: String, connection: UUID) async {
        let listener = state.withLock { $0.listener?.value }
        let detail = await listener?.withLiveConnection(connection: connection) { [self] in
            state.withLock { state -> String? in
                guard !state.closed.contains(connection) else { return nil }
                return state.voiceStopLogs[connection, default: VoiceStopLogWindow()]
                    .detail(reason: reason, at: configuration.voiceStopClock())
            }
        }
        if let detail, let detail { emit("ambient_voice_stop_ignored", connection: connection, detail: detail) }
    }
}

extension AmbientRightyoRouter {
    private func registerStopConfirmation(_ token: UUID, connection: UUID) -> String? {
        state.withLock { state in
            guard !state.closed.contains(connection), state.latest[connection] != nil else {
                return "connection_closed"
            }
            if let stopped = state.deviceVoiceStops[connection],
               stopped.duration(to: configuration.voiceStopClock()) < .seconds(10) { return "device_stopped" }
            state.stopConfirmations[connection, default: []].insert(token)
            return nil
        }
    }

    private func removeStopConfirmation(_ token: UUID, connection: UUID) {
        state.withLock { state in
            state.stopConfirmations[connection]?.remove(token)
            if state.stopConfirmations[connection]?.isEmpty == true { state.stopConfirmations[connection] = nil }
        }
    }
}
