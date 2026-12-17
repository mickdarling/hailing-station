// swiftlint:disable file_length
// The restore coordinator and its generation-bound privacy confirmation share the same lifetime and guards.
public import Foundation
import HailProtocol
import OSLog
public import Observation
import Synchronization

/// Production waits call `Task.sleep(for:)` directly; only tests inject `sleep`. Calling a stored closure-literal
/// sleep default from a Task aborted ("freed pointer was not the last allocation") on the macOS 15 runtime (#904).
func ambientSleep(for duration: Duration, injected sleep: (@Sendable (Duration) async throws -> Void)?) async throws {
    guard let sleep else { return try await Task.sleep(for: duration) }
    try await sleep(duration)
}

/// Shared across transport flaps. A veto revokes only the ambient wait, never the connection's retry loop.
final class AmbientReconnectPacing: Sendable {
    static let initialDelay: TimeInterval = 1.5
    static let maximumDelay: TimeInterval = 60
    private struct State {
        var next = AmbientReconnectPacing.initialDelay
        var cancelled = false
        var waiter: (id: UUID, task: Task<Void, Never>)?
    }
    private let state = Mutex(State())

    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func delay(jitterUnit: Double) -> TimeInterval {
        state.withLock {
            let delay = min(Self.maximumDelay, $0.next * (0.8 + 0.4 * min(max(jitterUnit, 0), 1)))
            $0.next = min(Self.maximumDelay, $0.next * 2)
            return delay
        }
    }

    func reset() { state.withLock { $0.next = Self.initialDelay } }

    func register(_ task: Task<Void, Never>?, id: UUID) -> Bool {
        state.withLock {
            guard !$0.cancelled, let task else { return false }
            $0.waiter = (id, task)
            return true
        }
    }

    func release(_ id: UUID) {
        state.withLock { if $0.waiter?.id == id { $0.waiter = nil } }
    }

    func cancel() {
        let waiter = state.withLock {
            $0.cancelled = true
            let waiter = $0.waiter
            $0.waiter = nil
            return waiter
        }
        waiter?.task.cancel()
    }
}

/// Device-side confirmation for the retained capture. A host notice is never an owner veto.
@MainActor
final class AmbientRestorePrivacy {
    var sleep: (@Sendable (Duration) async throws -> Void)?
    var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now }
    private var waiting: AmbientAudioBinding?
    private var began: ContinuousClock.Instant?
    private var requested = false
    private var sent = false
    private var confirmed = false
    private var completion: (@MainActor (Bool, AmbientListeningState.LegacyStopPath) -> Void)?
    private var timeout: Task<Void, Never>?
    private var send: Task<Void, Never>?

    func begin(_ binding: AmbientAudioBinding, store: HostConnectionStore,
               completion: @escaping @MainActor (Bool, AmbientListeningState.LegacyStopPath) -> Void) {
        guard waiting != binding else { return }
        cancel()
        waiting = binding
        began = now()
        self.completion = completion
        // Today's hosts ignore no-stream privacy: fail closed in 5 s. Private restoration depends on a host
        // per-connection pre-arm that confirms duck_mode on and starts the next stream private (or its parked state).
        timeout = Task { [weak self, sleep] in
            guard (try? await ambientSleep(for: .seconds(5), injected: sleep)) != nil, !Task.isCancelled else { return }
            self?.finish(false, binding: binding, failure: .privacyUnconfirmed)
        }
        send = Task { [weak self, weak store] in
            guard !Task.isCancelled, self?.waiting == binding else { return }
            self?.requested = true
            do {
                guard let store else { throw CancellationError() }
                try await store.reassertPrivacy(for: binding)
                guard self?.waiting == binding else { return }
                self?.sent = true
                self?.completeIfReady(binding)
            } catch { self?.finish(false, binding: binding, failure: .privacySendFailed) }
        }
    }

    func receive(on: Bool, snapshot: HostConnectionSnapshot) {
        guard snapshot.state == .ready else { return }
        receive(on: on, host: snapshot.id, generation: snapshot.connectionGeneration)
    }

    func receive(on: Bool, host: HostEndpoint.Identifier, generation: UUID?) {
        guard requested, let waiting, waiting.hostID == host,
              waiting.connectionGeneration == generation, let began else { return }
        let elapsed: Duration = now() - began
        guard on, elapsed < .seconds(5) else {
            return finish(false, binding: waiting, failure: .privacyUnconfirmed)
        }
        confirmed = true
        completeIfReady(waiting)
    }

    private func completeIfReady(_ binding: AmbientAudioBinding) {
        guard sent, confirmed, let began else { return }
        // An early notice is only half the proof: never cancel an outstanding send that may still fail.
        let elapsed: Duration = now() - began
        finish(elapsed < .seconds(5), binding: binding, failure: .privacyUnconfirmed)
    }

    func sendFailed(host: HostEndpoint.Identifier, generation: UUID) -> Bool {
        guard requested, let waiting, waiting.hostID == host, waiting.connectionGeneration == generation else {
            return false
        }
        finish(false, binding: waiting, failure: .privacySendFailed)
        return true
    }

    private func finish(_ confirmed: Bool, binding: AmbientAudioBinding,
                        failure: AmbientListeningState.LegacyStopPath) {
        guard waiting == binding else { return }
        let completed = completion
        cancel()
        completed?(confirmed, failure)
    }

    func cancel() {
        waiting = nil
        requested = false
        sent = false
        confirmed = false
        began = nil
        completion = nil
        timeout?.cancel()
        timeout = nil
        send?.cancel()
        send = nil
    }
}

/// One run's transport recovery (#904). Reassert known privacy; keep owner vetoes latched.
@MainActor
@Observable
public final class AmbientListeningReconnect {
    public enum Reason: Int64, Sendable {
        case ownerStop = 1, ownerSelection, endpointChanged, explicitDisconnect, privacy, modeChanged
        case bindingChanged, targetChanged, startFailed, nonTransport, timedOut, movedAway, reauthorizationNeeded
        case callAddressChanged, callPolicyChanged, targetPolicyChanged
    }
    public enum Outcome: Sendable { case applied, blocked, failed, interrupted }
    public struct Notice: Equatable, Sendable {
        public let id: UUID
        public let outcome: Outcome
        public let reason: Reason?
        init(id: UUID = UUID(), outcome: Outcome, reason: Reason?) {
            self.id = id
            self.outcome = outcome
            self.reason = reason
        }
        public var notificationTitle: String {
            if outcome == .interrupted { return "Hailing Station reconnecting" }
            return outcome == .applied ? "Hailing Station reconnected" : "Hailing Station stopped listening"
        }
        public var text: String {
            if reason == .callAddressChanged {
                return "listening stopped: host address changed during call"
            }
            if reason == .callPolicyChanged {
                return AmbientRefusal.callPolicyStopReason
            }
            if reason == .targetPolicyChanged {
                return AmbientRefusal.policyStopReason
            }
            if reason == .reauthorizationNeeded {
                return "Listening stopped; re-authorization needed. Choose a destination to continue."
            }
            if outcome == .interrupted { return "Connection dropped again; still reconnecting" }
            return outcome == .applied ? "Connection dropped and reconnected; listening resumed"
                : "Connection dropped; listening stopped, tap to resume"
        }
    }
    public private(set) var binding: AmbientAudioBinding?
    public private(set) var hostName: String?
    public private(set) var notice: Notice?
    @ObservationIgnored public var onNotice: (@MainActor (Notice) -> Void)?
    @ObservationIgnored weak var controller: AmbientListeningController?
    @ObservationIgnored weak var store: HostConnectionStore?
    private var captureRequiresPrivacy = false
    private var capturePrivacyBinding: AmbientAudioBinding?
    @ObservationIgnored var sleep: (@Sendable (Duration) async throws -> Void)?
    @ObservationIgnored var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now }
    @ObservationIgnored let privacyConfirmation = AmbientRestorePrivacy()
    private(set) var acceptance: AmbientResumeAcceptance?
    @ObservationIgnored private var acceptanceTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private(set) var pacing: AmbientReconnectPacing?
    private var pending: Pending?
    typealias StopReason = AmbientListeningState.StopReason
    private var latchedVeto: (reason: Reason, stop: StopReason)?
    private var renewed = false
    private var overlapDelay = 1
    private(set) var replacedAppliedNotice = false
    private var selectionGeneration: UUID?
    private struct Pending {
        let id = UUID()
        let droppedGeneration: UUID
        var endpoint: HostEndpoint
        let binding: AmbientAudioBinding
        let target: TargetInfo?
        let began: ContinuousClock.Instant
        var privateBeforeDrop: Bool
        var waitingStream: UUID?
    }
    public init() {}
    public var isPending: Bool { pending != nil }
    public var status: String? { isPending ? "Reconnecting…" : nil }
    public var wantsListening: Bool { isPending }
    var isReauthorizing: Bool { isPending && !renewed && selectionGeneration != nil }
    func ownerStarted() {
        overlapDelay = 1
        latchedVeto = nil; notice = nil; replacedAppliedNotice = false
        captureResumed()
        pacing?.cancel()
        pacing = nil
        cancelAcceptance()
    }
    func block(_ reason: Reason, stop: StopReason) {
        // The first veto keeps both its reconnect notice and its originating stop reason.
        latchedVeto = latchedVeto ?? (reason, stop)
        cancelAcceptance()
        privacyConfirmation.cancel()
        let stopping = isPending || controller?.pausedReason != nil
        if isPending { finish(.blocked, reason: latchedVeto?.reason) }
        if stopping {
            controller?.cancelTransportRestore(reason: latchedVeto?.reason, stop: latchedVeto?.stop ?? stop)
        }
    }
    func drop(_ snapshot: HostConnectionSnapshot, store: HostConnectionStore) {
        guard let controller, controller.isOn, controller.isListening || controller.pausedReason != nil,
              let current = controller.binding,
              current.hostID == snapshot.id else { return }
        // Send and receive can report one loss. A real drop during a same-socket stream wait
        // must retire that timer, including after admission reopened but before fresh PCM.
        if pending?.droppedGeneration == snapshot.connectionGeneration, pending?.waitingStream == nil { return }
        cancelAcceptance()
        controller.suspendTransport() // Every gap closes admission, including a renewed stream with no PCM yet.
        let interrupted = pending
        // Flapping: each interrupted attempt ends once as interrupted; the next drop owns a new attempt and notice.
        // Flaps retain the same pacing owner, including an unconfirmed private restore.
        if interrupted != nil { finish(.interrupted, reason: .startFailed) }
        binding = current
        hostName = snapshot.endpoint.name
        if interrupted == nil { notice = nil }
        renewed = false
        replacedAppliedNotice = false
        selectionGeneration = nil
        let began = interrupted?.began ?? now()
        pending = Pending(droppedGeneration: snapshot.connectionGeneration,
                          endpoint: snapshot.endpoint, binding: current,
                          target: interrupted?.target ?? snapshot.targets.first { $0.id == current.targetID },
                          began: began,
                          privateBeforeDrop: interrupted?.privateBeforeDrop == true
                              || store.duckMode[snapshot.id]?.isOn() == true)
        if pacing == nil { pacing = AmbientReconnectPacing() }
        if let latchedVeto { return block(latchedVeto.reason, stop: latchedVeto.stop) }
        if store.privacyLocal[snapshot.id]?.request != nil {
            return block(.privacy, stop: .legacy(.privacyUnconfirmed))
        }
    }

    func finish(_ outcome: Outcome, reason: Reason?) {
        guard let pending else { return }
        self.pending = nil
        retryTask?.cancel()
        retryTask = nil
        privacyConfirmation.cancel()
        if outcome != .interrupted {
            pacing?.cancel()
            pacing = nil
        }
        notice = Notice(outcome: outcome, reason: reason)
        let elapsed = pending.began.duration(to: now()).components
        controller?.diagnostics?.record(.captureState, [
            .state: .token("reconnecting"), .on: .boolean(outcome == .applied),
            .error: .integer(reason?.rawValue ?? 0), .code: .token(outcome == .failed ? "resume_failed" : "other"),
            .ms: .integer(max(0, elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
        ])
        if let token = reason?.diagnosticToken {
            Logger(subsystem: "com.mickdarling.hailing-station", category: "ambient-restore")
                .notice("\(token, privacy: .public)")
        }
        if let notice { onNotice?(notice) }
    }
}

extension AmbientListeningReconnect {
    func receive(_ snapshot: HostConnectionSnapshot, previous: HostConnectionSnapshot?, store: HostConnectionStore) {
        recordDrop(snapshot, previous: previous, store: store)
        if case .failed(let reason) = snapshot.state, reason.hasPrefix("host error: "),
           controller?.pausedReason != nil, controller?.binding?.hostID == snapshot.id,
           controller?.binding?.connectionGeneration == snapshot.connectionGeneration,
           AmbientRefusal.isPolicyStop(HostConnectionFailure.remote(String(reason.dropFirst("host error: ".count)))) {
            block(.callPolicyChanged, stop: .policyDenied)
            return
        }
        guard let intent = pending, intent.binding.hostID == snapshot.id else { return }
        if case .failed(let reason) = snapshot.state {
            let unauthorized = reason.hasPrefix("host error: unauthorized:")
            return block(unauthorized ? .reauthorizationNeeded : .nonTransport,
                         stop: unauthorized ? .policyDenied : .legacy(.replacementFailed))
        }
        if snapshot.state == .disconnected { return block(.explicitDisconnect, stop: .legacy(.socketBindingLost)) }
        if snapshot.endpoint != intent.endpoint {
            if snapshot.endpoint.url != intent.endpoint.url, controller?.pausedReason != nil {
                return block(.callAddressChanged, stop: .unsafeEndpointChange)
            }
            return block(.endpointChanged, stop: snapshot.endpoint.url == intent.endpoint.url
                         ? .legacy(.socketBindingLost) : .unsafeEndpointChange)
        }
        guard snapshot.state == .ready, snapshot.receivedTargetList else { return }
        if !snapshot.capabilities.contains(HostConnection.streamAudioCapability) {
            return block(.bindingChanged, stop: .capabilityRemoved)
        }
        if !snapshot.targets.contains(where: { $0 == intent.target && $0.alive }) {
            return block(.targetChanged, stop: .targetLoss(intent.binding.targetID, in: snapshot))
        }
        reauthorize(snapshot, intent: intent, store: store)
    }
    private func recordDrop(_ snapshot: HostConnectionSnapshot, previous: HostConnectionSnapshot?,
                            store: HostConnectionStore) {
        if previous?.state == .ready, let previous {
            switch snapshot.state {
            case .reconnecting, .connecting: drop(previous, store: store)
            default: break // Protocol failures and explicit disconnects never arm recovery.
            }
        }
    }
    private func reauthorize(_ snapshot: HostConnectionSnapshot, intent: Pending, store: HostConnectionStore) {
        guard snapshot.connectionGeneration != intent.binding.connectionGeneration,
              snapshot.connectionGeneration != intent.droppedGeneration,
              selectionGeneration != snapshot.connectionGeneration else { return }
        selectionGeneration = snapshot.connectionGeneration
        // Background recovery cannot depend on the foreground-only remembered-selection view task.
        Task { [weak self, weak store] in
            guard let self, let store, self.pending?.id == intent.id,
                  self.selectionGeneration == snapshot.connectionGeneration,
                  store.snapshots[snapshot.id]?.connectionGeneration == snapshot.connectionGeneration else { return }
            try? await store.selectTarget(host: snapshot.id, targetID: intent.binding.targetID, restoring: true)
        }
    }
    func selectionFailed(_ error: any Error, snapshot: HostConnectionSnapshot, store: HostConnectionStore) {
        guard isPending, binding?.hostID == snapshot.id else { return }
        if AmbientListeningController.isTransportError(error) {
            drop(snapshot, store: store)
            retryTransport(snapshot, store: store)
            return
        }
        let reason: Reason
        let stop: StopReason
        switch error {
        case HostConnectionFailure.unsupportedCapability("select_target"):
            reason = .reauthorizationNeeded
            stop = .capabilityRemoved
        case HostConnectionFailure.remote(let message) where message.hasPrefix("unauthorized:"):
            reason = .reauthorizationNeeded
            stop = .policyDenied
        default:
            reason = .nonTransport
            stop = .legacy(.replacementFailed)
        }
        veto(reason, host: snapshot.id, stop: stop)
    }
    private func retryTransport(_ snapshot: HostConnectionSnapshot, store: HostConnectionStore) {
        guard retryTask == nil, let intent = pending,
              allowsTransportRetry(host: snapshot.id, generation: snapshot.connectionGeneration) else { return }
        // The replacement receive loop outlives the audio send whose admission was just retired.
        retryTask = AmbientSendAdmission.$current.withValue(nil) {
            Task { [weak self, weak store] in
                guard let self, let store, self.pending?.id == intent.id, !Task.isCancelled else { return }
                _ = await store.retryAmbientTransport(host: snapshot.id, generation: snapshot.connectionGeneration)
            }
        }
    }
    func allowsTransportRetry(host id: HostEndpoint.Identifier, generation: UUID) -> Bool {
        guard latchedVeto == nil, let pending, pending.binding.hostID == id, pending.droppedGeneration == generation,
              controller?.isOn == true,
              controller?.isListening == true || controller?.pausedReason != nil else { return false }
        return true
    }
    /// Reauthorize the same selection on a new generation. No fresh capture start or foreground requirement.
    func restore(store: HostConnectionStore) {
        // A closing socket can release its selection waiter before reconnecting is published.
        guard let intent = pending, !renewed,
              let current = store.ambientBinding(host: intent.binding.hostID, targetID: intent.binding.targetID),
              current.connectionGeneration != intent.binding.connectionGeneration,
              current.connectionGeneration != intent.droppedGeneration else { return }
        guard current.selection == intent.binding.selection,
              store.snapshots[current.hostID]?.endpoint == intent.endpoint else {
            return block(.bindingChanged, stop: .legacy(.socketBindingLost))
        }
        if store.privacyLocal[current.hostID]?.request != nil {
            return block(.privacy, stop: .legacy(.privacyUnconfirmed))
        }
        if intent.privateBeforeDrop {
            privacyConfirmation.sleep = sleep
            privacyConfirmation.now = now
            privacyConfirmation.begin(current, store: store) { [weak self, weak store] confirmed, failure in
                guard let self, let store, self.pending?.id == intent.id, !self.renewed else { return }
                guard confirmed else {
                    self.finish(.failed, reason: .privacy)
                    self.controller?.cancelTransportRestore(stop: .legacy(failure))
                    return
                }
                guard store.ambientBinding(host: current.hostID, targetID: current.targetID) == current else { return }
                self.resume(current)
            }
        } else { resume(current) }
    }
    private func resume(_ current: AmbientAudioBinding) {
        guard let controller else { return }
        renewed = true // Host notices after this are normal listening state, never an owner action during the gap.
        binding = current
        if pending?.privateBeforeDrop == true { capturePrivacyBinding = current }
        if !controller.restoreTransport(current) {
            finish(.failed, reason: .startFailed)
            controller.cancelTransportRestore(stop: .legacy(.systemCaptureEnded))
        }
    }
    // Ambient has no positive host acceptance acknowledgement. A later refusal revises the same outcome
    // only for the restored stream before its post-segment round trip proves the host kept listening.
    func refused(reason: Reason, streamID: UUID?, binding: AmbientAudioBinding?) {
        guard let previous = notice, previous.outcome == .applied, renewed,
              let acceptance, acceptance.streamID == streamID, acceptance.binding == binding else { return }
        let elapsed: Duration = now() - acceptance.began
        guard elapsed < .seconds(60) else { cancelAcceptance(); return }
        replacedAppliedNotice = true
        notice = Notice(id: previous.id, outcome: .failed, reason: reason)
        cancelAcceptance()
        if let notice { onNotice?(notice) }
    }
    func sent(_ audio: AudioPayload) {
        if isPending, renewed, audio.isResume { finish(.applied, reason: nil) }
    }
    func sendFailed(_ error: any Error, audio: AudioPayload, binding: AmbientAudioBinding,
                    store: HostConnectionStore) {
        dropAfterSendFailure(error, streamID: audio.streamID, binding: binding, store: store)
    }

    @discardableResult
    func dropAfterSendFailure(_ error: any Error, streamID: UUID?, binding: AmbientAudioBinding,
                              store: HostConnectionStore) -> Bool {
        guard AmbientSendAdmission.isCurrent else { return false }
        if waitForStream(error, streamID: streamID, binding: binding, store: store) { return true }
        guard controller?.isListening == true,
              !(error is CancellationError), (error as? URLError)?.code != .cancelled,
              !(error is EncodingError), !(error is AmbientAudioError),
              AmbientListeningController.isTransportError(error),
              controller?.ownsAudio(streamID, binding: binding) == true,
              store.ambientBinding(host: binding.hostID, targetID: binding.targetID) == binding,
              let snapshot = store.snapshots[binding.hostID] else { return false }
        drop(snapshot, store: store)
        retryTransport(snapshot, store: store)
        return true
    }
    /// The gate knows its own idle endings and can recognize an overlapping socket (#1600).
    /// Keep the selected socket and its replies alive. Revoke admission immediately, including
    /// when the refusal arrives before the sender's continuation.
    func waitForStream(_ error: any Error, streamID: UUID?, binding: AmbientAudioBinding,
                       store: HostConnectionStore) -> Bool {
        guard case HostConnectionFailure.remote(let message) = error,
              message == "not_allowed: ambient stopped: stream idle"
                || message == "not_allowed: ambient stopped: reconnect overlap",
              let streamID, controller?.isListening == true, controller?.pausedReason == nil,
              controller?.ownsAudio(streamID, binding: binding) == true,
              store.ambientBinding(host: binding.hostID, targetID: binding.targetID) == binding,
              let snapshot = store.snapshots[binding.hostID] else { return false }
        if pending?.waitingStream == streamID { return true }
        if pending?.droppedGeneration == snapshot.connectionGeneration, !renewed { return true }
        drop(snapshot, store: store)
        guard let intent = pending, intent.droppedGeneration == snapshot.connectionGeneration else { return true }
        pending?.waitingStream = streamID
        let overlap = message.hasSuffix("reconnect overlap")
        let delay = overlap ? overlapDelay : 1
        overlapDelay = overlap ? min(30, delay * 2) : 1
        retryTask = AmbientSendAdmission.$current.withValue(nil) {
            Task { [weak self, weak store, sleep] in
                guard (try? await ambientSleep(for: .seconds(delay), injected: sleep)) != nil,
                      !Task.isCancelled, let self, let store, self.pending?.id == intent.id,
                      !self.renewed, self.controller?.binding == binding,
                      store.ambientBinding(host: binding.hostID, targetID: binding.targetID) == binding,
                      store.snapshots[binding.hostID]?.endpoint == intent.endpoint else { return }
                self.retryTask = nil
                // A private stream needs a fresh connection and a new pre-arm confirmation.
                if self.pending?.privateBeforeDrop == true {
                    self.pending?.waitingStream = nil
                    self.retryTransport(snapshot, store: store)
                } else {
                    self.resume(binding)
                }
            }
        }
        return true
    }

    func veto(_ reason: Reason, host: HostEndpoint.Identifier, stop: StopReason) {
        // A completed restore retains presentation state, but only a pending restore owns this run's veto.
        if controller?.binding?.hostID == host || (isPending && binding?.hostID == host) { block(reason, stop: stop) }
    }
}

// Acceptance is scoped to one restored stream, never to the listening run or a scheduling delay.
extension AmbientListeningReconnect {
    func confirmAcceptance(of audio: AudioPayload, binding: AmbientAudioBinding, on connection: HostConnection) {
        guard audio.isResume, renewed, isPending, self.binding == binding, let streamID = audio.streamID else {
            return
        }
        cancelAcceptance()
        // The refusal backstop starts at this stream's restoration, independently of outage duration.
        let proof = AmbientResumeAcceptance(streamID: streamID, binding: binding, began: now())
        acceptance = proof
        acceptanceTask = Task { [weak self] in
            do { try await connection.confirmRoundTrip(for: proof) } catch { return }
            self?.accepted(proof)
        }
    }

    /// Keep the owner's destination authorization while replacing this host's transport and confirmation.
    func refreshEndpoint(_ endpoint: HostEndpoint, previous: HostConnectionSnapshot?,
                         store: HostConnectionStore) -> Bool {
        guard let previous, previous.id == endpoint.id else { return false }
        if previous.endpoint.url != endpoint.url, controller?.pausedReason != nil,
           controller?.binding?.hostID == endpoint.id {
            block(.callAddressChanged, stop: .unsafeEndpointChange)
            return false
        }
        if !isPending { drop(previous, store: store) }
        guard !(previous.endpoint.url.scheme?.lowercased() == "wss" && endpoint.url.scheme?.lowercased() == "ws")
        else { return false }
        guard pending?.binding.hostID == endpoint.id else { return false }
        confirmedPrivacy(on: store.duckMode[endpoint.id]?.isOn() == true, host: endpoint.id)
        controller?.suspendTransport()
        retryTask?.cancel()
        retryTask = nil
        cancelAcceptance()
        privacyConfirmation.cancel()
        renewed = false
        selectionGeneration = nil
        pending?.endpoint = endpoint
        hostName = endpoint.name
        return true
    }

    /// A confirmed private point in this recovery remains a requirement for every replacement transport.
    func confirmedPrivacy(on: Bool, host: HostEndpoint.Identifier) {
        guard on, pending?.binding.hostID == host else { return }
        pending?.privateBeforeDrop = true
    }

    func accepted(_ proof: AmbientResumeAcceptance) {
        guard acceptance === proof else { return }
        overlapDelay = 1
        acceptance = nil
        acceptanceTask = nil
        if isPending, renewed { finish(.applied, reason: nil) }
    }

    private func cancelAcceptance() {
        acceptanceTask?.cancel()
        acceptanceTask = nil
        acceptance = nil
    }
}

/// Retain the ping identity so ordered receive callbacks can observe its pong even before the waiter resumes.
final class AmbientResumeAcceptance: Sendable {
    let nonce = UUID().uuidString.lowercased()
    let streamID: UUID
    let binding: AmbientAudioBinding
    let began: ContinuousClock.Instant
    private let registration = Mutex<UInt64?>(nil)
    var token: UInt64? { registration.withLock { $0 } }

    init(streamID: UUID, binding: AmbientAudioBinding, began: ContinuousClock.Instant) {
        self.streamID = streamID
        self.binding = binding
        self.began = began
    }

    func register(_ token: UInt64?) { registration.withLock { $0 = token } }
}

public extension AmbientListeningReconnect.Reason {
    /// Fixed local log vocabulary; device diagnostics retain the numeric reason for older hosts.
    var diagnosticToken: String? { self == .reauthorizationNeeded ? "reauthorization_needed" : nil }
}

/// Fresh microphone streams use the same generation-bound reassertion as transport restoration (#904).
extension AmbientListeningReconnect {
    var canResumeCapture: Bool { latchedVeto == nil && (!isPending || renewed) }

    func capturePaused() {
        capturePrivacyBinding = nil
        if let host = controller?.binding?.hostID {
            captureRequiresPrivacy = store?.duckMode[host]?.isOn() == true || pending?.privateBeforeDrop == true
        }
    }

    func captureResumed() {
        privacyConfirmation.cancel()
        captureRequiresPrivacy = false
        capturePrivacyBinding = nil
    }

    func prepareCaptureResume(_ current: AmbientAudioBinding) -> Bool {
        guard canResumeCapture else { return false }
        if store?.privacyLocal[current.hostID]?.request != nil {
            block(.privacy, stop: .legacy(.privacyUnconfirmed))
            return false
        }
        let privateNow = store?.duckMode[current.hostID]?.isOn() == true
        guard captureRequiresPrivacy || privateNow else { return true }
        if capturePrivacyBinding == current { return true }
        guard let store else { return false }
        if reopenPrivateCaptureTransport(current, store: store) {
            return false
        }
        privacyConfirmation.sleep = sleep
        privacyConfirmation.now = now
        privacyConfirmation.begin(current, store: store) { [weak self] confirmed, failure in
            guard let self, self.canResumeCapture, self.controller?.isOn == true,
                  self.controller?.pausedReason != nil, self.controller?.binding == current else { return }
            guard confirmed else {
                self.controller?.diagnostics?.record(.captureError, [.code: .token("resume_failed")])
                return self.block(.privacy, stop: .legacy(failure))
            }
            self.capturePrivacyBinding = current
            self.controller?.retryPausedCapture()
        }
        return false
    }

    private func reopenPrivateCaptureTransport(_ current: AmbientAudioBinding, store: HostConnectionStore) -> Bool {
        guard current == controller?.binding, !isPending,
              let snapshot = store.snapshots[current.hostID],
              snapshot.connectionGeneration == current.connectionGeneration else { return false }
        // An already-private host sends no same-socket confirmation. Its pre-arm only accepts a
        // fresh connection: retain call intent and use the ordinary paced reconnect/selection path.
        drop(snapshot, store: store)
        retryTransport(snapshot, store: store)
        return true
    }
}
