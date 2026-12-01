// The host's policy transaction helpers intentionally remain beside the actor state they protect.
// swiftlint:disable file_length
import Foundation
import Synchronization
public import HailProtocol
public enum HostError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownTarget(String)
    case adapterUnavailable(kind: String, reason: String)
    case refused(SanitizeError)
    case denied(Denial)
    case partial(delivered: [String], reason: HostPartialReason)
    case policyUnavailable(String)

    /// Retains source compatibility for existing literals, interpolations and String variables.
    public static func partial(delivered: [String], reason: String) -> Self {
        .partial(delivered: delivered, reason: .text(reason))
    }

    public var description: String {
        switch self {
        case .unknownTarget(let target): "unknownTarget(\(String(reflecting: target)))"
        case .adapterUnavailable(let kind, let reason):
            "adapterUnavailable(kind: \(String(reflecting: kind)), reason: \(String(reflecting: reason)))"
        case .refused(let reason): "refused(\(String(reflecting: reason)))"
        case .denied(let denial): "denied(\(denial))"
        case .partial(let delivered, let reason):
            "partial(delivered: \(delivered), reason: \(String(reflecting: reason.description)))"
        case .policyUnavailable(let reason): "policyUnavailable(\(String(reflecting: reason)))"
        }
    }
}

/// Preserves structured adapter evidence while retaining the existing CLI representation.
public enum HostPartialReason: Sendable, Equatable, CustomStringConvertible {
    case text(String)
    case dialog(DialogBlock)

    public var description: String {
        switch self {
        case .text(let text): text
        case .dialog(let block): "\(AdapterError.blockedByDialog(block))"
        }
    }
}
final class ObservationCleanup: Sendable {
    private let lease: Mutex<ProviderObservation?>
    private let stopping = Mutex(false)
    init(_ lease: ProviderObservation) { self.lease = Mutex(lease) }
    var isStopping: Bool { stopping.withLock { $0 } }
    func cancel(stopping: Bool = false) {
        if stopping { self.stopping.withLock { $0 = true } }
        lease.withLock { value in let old = value; value = nil; return old }?.cancel()
    }
}
/// Immutable caller proof is captured at request construction, before dispatch/registry actor suspension.
private struct HostDispatchRequest: Sendable {
    let target: String
    let device: String
    let confirmedHash: String?
    let expectedBinding: String?
    let turn: ProviderTurnContext?
    let origin: DeliveryOrigin
    let classification: DeliveryClassification
    var policyGeneration: TargetPolicyGeneration?
    let heldScope = HeldSendScope.current
    let taskHandoff = TaskProgressWakeScope.beforeHandoff

    let retained = TaskProgressWakeScope.retained

    func deliveryAuthority(observingPolicy: Bool) throws -> DeliveryAuthority? {
        guard let policyGeneration else {
            guard retained == nil, heldScope == nil, taskHandoff == nil, classification == .ordinary else {
                throw HostError.denied(.notAllowed(target))
            }
            return nil
        }
        let authority = (retained ?? RetainedDeliveryStages()).composed(
            policy: policyGeneration, handoff: taskHandoff, held: heldScope, classification: classification
        )
        guard observingPolicy else { return authority }
        // The Herdr preflight RPC can outlast a policy edit made by another process. Observe the
        // store before entering the retained gates, which hold through the first nonblocking write.
        return DeliveryAuthority(admission: DeliveryAdmission(gates: [
            .targetPolicy: .init(validate: {
                policyGeneration.observePolicy()
                try authority.requireCurrent()
            }, perform: { operation in
                policyGeneration.observePolicy()
                try authority.admit(operation)
            })
        ]), classification: classification)
    }
}

/// Host composition root (#10): registry, policy (#41), and a sanitised path re-evaluated before every line.
public actor HailHost {
    public static let confirmationWindow: Duration = .seconds(120)
    /// Read-backs outstanding at once; past this the oldest is dropped, so asking is never a way to grow memory.
    public static let pendingLimit = 64
    /// The whole-prompt cap for a local RightyO request (#183, #200): the direct `haild rightyo` host and the
    /// daemon's local-socket dispatch path both sanitise under this one policy. Phone text frames never do.
    public static let localPromptSanitizing = SanitizePolicy(maxCharacters: 1_200_000, maxUTF8Bytes: 1_200_000)
    /// Bound to true only by `HostSession.dispatch` (the owner-only local socket, #188) for its own handoff,
    /// so that send alone sanitises under `dispatchSanitizing`. Every other caller, phone frames included,
    /// keeps the host's `sanitizing` policy. Only the cap changes: newline rule, guard, tier, lockdown,
    /// binding and rate limit run exactly as on any other send.
    @TaskLocal static var localDispatchIngress = false
    /// The line cap for a phone request that carries a paste (#608): the whole framed line from `PastedContent`.
    public static let pastedSanitizing = PastedContent.lineCap
    public let registry: Registry
    private let sanitizing: SanitizePolicy
    private let dispatchSanitizing: SanitizePolicy
    private let pasteSanitizing: SanitizePolicy
    private let store: any PolicyStore
    private let requestNow: @Sendable () -> ContinuousClock.Instant
    nonisolated let heldRequests = HeldRequestStore()
    nonisolated let heldNoticeWindow: Duration
    private let window: Duration
    private var policy: Policy
    private var policyRevision = UUID()
    nonisolated private let heldPolicyRevision = Mutex(UUID())
    nonisolated private let heldLockdown = Mutex(false)
    nonisolated let targetPolicy: TargetPolicyAuthority
    private let replyPublicationAuthority = ReplyPublicationAuthority()
    private let voiceGuardLog: @Sendable (String) -> Void
    private var evaluator: PolicyEvaluator
    private var limiter = RateLimiter()
    private var pending: [String: ContinuousClock.Instant] = [:]
    var lockdown = LockdownState()
    public private(set) var policyFailure: String?
    public init(
        registry: Registry, sanitizing: SanitizePolicy = SanitizePolicy(), store: any PolicyStore,
        confirmationWindow: Duration = HailHost.confirmationWindow,
        requestNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        voiceGuardLog: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.registry = registry
        self.sanitizing = sanitizing
        // The host's own newline rule stands; a dispatch or a paste only gets its own length caps.
        dispatchSanitizing = sanitizing.widened(to: Self.localPromptSanitizing)
        pasteSanitizing = sanitizing.widened(to: Self.pastedSanitizing)
        self.store = store
        targetPolicy = TargetPolicyAuthority(store: store)
        window = confirmationWindow
        heldNoticeWindow = min(confirmationWindow, .seconds(3_600))
        self.requestNow = requestNow
        self.voiceGuardLog = voiceGuardLog ?? { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        var loaded = Policy()
        do {
            loaded = try store.load()
        } catch {
            policyFailure = "\(error)"
            loaded = Policy()
        }
        policy = loaded
        evaluator = try PolicyEvaluator(policy: loaded)
        targetPolicy.update(policyFailure == nil ? loaded : nil)
    }
    /// Every adapter's targets, merged and sorted (#10 item 2).
    public func targets() async throws -> [TargetInfo] { try await registry.targets() }
    /// Kinds that failed to list on the most recent `targets()` call, with the reason.
    public func listingFailures() async -> [String: String] { await registry.lastFailures }
    /// A single actor turn reads effective memory only; status never refreshes or admits delivery.
    public var voiceGuardsStatus: LocalVoiceGuardsReport {
        let value: LocalVoiceGuardsReport.Value = policyFailure != nil ? .unusable
            : (policy.voiceGuards == .on ? .on : .off)
        return LocalVoiceGuardsReport(value: value, enforced: true)
    }

    public var currentPolicy: Policy { policy }
    public nonisolated var policySummary: String { store.summary }
    /// In-memory policy only, not a registry/binding lease or recipient grant. No suspension occurs
    /// between this coherent actor-state check and issuance; later publication must execute under it.
    package func replyPublicationPermit(for binding: ProviderSessionBinding) -> ReplyPublicationPermit? {
        guard policyFailure == nil, !lockdown.isOn,
              let allowed = policy.targets[binding.targetID], allowed.binding == binding.sessionID,
              allowed.tier != .locked else { return nil }
        return replyPublicationAuthority.issuePermit()
    }
    /// Sanitises `text`, asks the policy, and delivers line by line to `id`. A `needsConfirmation` outcome
    /// carries the read-back; send the same text again with its `hash` as `confirmedHash` to deliver.
    @discardableResult
    public func send(
        _ text: String, to id: String, from device: String = "keyboard", confirmedHash: String? = nil,
        expectedBinding: String? = nil
    ) async throws -> SendOutcome {
        try await dispatch(text, request: HostDispatchRequest(
            target: id, device: device, confirmedHash: confirmedHash,
            expectedBinding: expectedBinding, turn: nil, origin: .ordinary, classification: .ordinary
        ))
    }

    /// Explicit structured dispatch; capabilities and context do not bypass any delivery policy.
    public func send(
        _ text: String, context: ProviderTurnContext, from device: String = "keyboard", confirmedHash: String? = nil
    ) async throws -> SendOutcome {
        try await dispatch(text, request: HostDispatchRequest(
            target: context.binding.targetID, device: device, confirmedHash: confirmedHash,
            expectedBinding: context.binding.sessionID, turn: context, origin: .ordinary, classification: .ordinary
        ))
    }

    /// Sends one literal Escape to an allowed, still-bound target. Escape is a safety control rather
    /// than content delivery, so an explicit tap remains available at the confirm tier; locked targets
    /// and host lockdown still refuse it.
    public func escape(_ id: String) async throws {
        let binding = try await controlBinding(id)
        try await registry.escape(id, binding: binding)
    }
    /// Drops a read-back the user declined, so "cancel" ends it now rather than at the window (#41 item 2).
    @discardableResult
    public func cancel(_ hash: String) -> Bool { pending.removeValue(forKey: hash) != nil }
    /// Allows `id` at the binding its adapter reports now (#41 item 1); an unlisted or unbound target cannot
    /// be allowed. Saved before it takes effect. Re-allowing re-pins the binding (the answer to a rebound).
    public func allow(_ id: String, tier: Tier = .confirm, capture: Bool = false) async throws -> TargetPolicy {
        try requirePolicy()
        guard let binding = try await listed(id).binding else { throw HostError.denied(.unbound(id)) }
        try commit(target: id) { try $0.allow(id, binding: binding, tier: tier, capture: capture) }
        return TargetPolicy(tier: tier, capture: capture, binding: binding)
    }
    /// Returns false when `id` was not allowed, so a CLI can say so; a deny of the unknown is not an error.
    public func deny(_ id: String) throws -> Bool {
        try requirePolicy()
        var wasAllowed = false
        try commit(target: id) { policy in
            wasAllowed = policy.targets[id] != nil
            policy.deny(id)
        }
        return wasAllowed
    }
    public func setTier(_ tier: Tier, for id: String) throws -> Bool {
        try requirePolicy()
        var wasAllowed = false
        try commit(target: id) { wasAllowed = $0.setTier(tier, for: id) }
        return wasAllowed
    }
}
extension HailHost {
    // Confirmation consumption and first evaluation must share this actor turn.
    // swiftlint:disable:next function_body_length
    private func dispatch(_ text: String, request: HostDispatchRequest) async throws -> SendOutcome {
        var dispatch = request
        let id = dispatch.target
        try await HeldPeerScope.requireCurrent()
        try requireSendPreflight()
        try dispatch.policyGeneration?.requireCurrent()
        var lines = try sanitizedLines(text, classification: dispatch.classification)
        let listed = try await dispatchListing(dispatch, lineCount: lines.count)
        try pinLocalHerdrPolicy(for: listed, request: &dispatch)
        try dispatch.policyGeneration?.requireCurrent()
        // Commit the first dispatch attempt after policy I/O, before consuming one-shot confirmation.
        // No further cancellation observation occurs before its adapter handoff; later lines may stop.
        try Task.checkCancellation()
        let guardLines = try screenPaste(&lines, classification: dispatch.classification)
        var request = DeliveryRequest(
            target: id, binding: listed.binding, lines: lines, device: dispatch.device, guardLines: guardLines,
            origin: dispatch.origin
        )
        // No suspension from here to the first evaluation: the consumed token cannot go stale in between.
        let confirmed = HeldSendScope.current == nil ? consume(dispatch.confirmedHash, for: request) : false
        let confirmedRevision = policyRevision
        var delivered: [String] = []
        var skipped: [GuardHit] = []
        defer { logSkippedGuards(skipped) }
        for (index, line) in lines.enumerated() {
            try requireCurrentLine(delivered, index: index, policyGeneration: dispatch.policyGeneration)
            request.lines = Array(lines[index...])
            let evaluation = evaluator.evaluateWithEvidence(
                request, lockdown: lockdown.isOn, limiter: limiter, now: requestNow()
            )
            skipped.append(contentsOf: skippedGuards(in: evaluation, request: request))
            var decision = evaluation.decision
            let heldConfirmation: Bool
            if HeldSendScope.current != nil, case .confirm = decision {
                heldConfirmation = consume(dispatch.confirmedHash, for: request)
            } else { heldConfirmation = false }
            // A confirmation turns a read-back into delivery and nothing else: every denial stands.
            if confirms(evaluation, confirmed: (confirmed || heldConfirmation) && confirmedRevision == policyRevision) {
                decision = .deliver
            }
            switch decision {
            case .deliver:
                if let scope = HeldSendScope.current, scope.renewOnly || requestNow() >= scope.entry.expires {
                    return .needsConfirmation(issue(request, reason: "notice renewal", evaluation: evaluation))
                }
            case .confirm(let reason, let hits):
                guard delivered.isEmpty else { throw HostError.partial(delivered: delivered, reason: reason) }
                RightyoGuardRefusal.current?.record(hits, patterns: policy.guardPatterns)
                return .needsConfirmation(issue(request, reason: reason, evaluation: evaluation))
            case .denied(let denial):
                guard delivered.isEmpty else { throw HostError.partial(delivered: delivered, reason: "\(denial)") }
                if case .rateLimited = denial, HostSession.ambientHeldRequests, HeldSendScope.current == nil {
                    return .needsConfirmation(issue(request, reason: "rate_limited", evaluation: evaluation))
                }
                throw HostError.denied(denial)
            }
            // Recorded before the suspension, so concurrent sends cannot all pass admission on one history;
            // an attempt the adapter then refuses still spent its slot (fail closed).
            limiter.record(request, at: requestNow())
            try await deliverLine(line, request: dispatch, binding: listed.binding, delivered: delivered)
            delivered.append(line)
        }
        return .delivered(delivered)
    }
    private func skippedGuards(in evaluation: PolicyEvaluation, request: DeliveryRequest) -> [GuardHit] {
        guard request.origin == .ambient, policy.voiceGuards == .off,
              evaluation.decision == .deliver else { return [] }
        return evaluation.guardOutcomes
    }

    /// One record per request, from existing evaluations only. Timeouts never claim a match.
    private func logSkippedGuards(_ outcomes: [GuardHit]) {
        guard !outcomes.isEmpty else { return }
        let matches = Set(outcomes.filter { $0.outcome == .match }.map(\.name)).sorted()
        let timeouts = Set(outcomes.filter { $0.outcome == .timeout }.map(\.name)).sorted()
        var event: [String: Any] = ["event": "voice_guard_skipped", "rules": matches]
        if !timeouts.isEmpty { event["timeout"] = true; event["timeoutRules"] = timeouts }
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        voiceGuardLog(line)
    }

    private func confirms(_ evaluation: PolicyEvaluation, confirmed: Bool) -> Bool {
        guard confirmed, case .confirm = evaluation.decision else { return false }
        guard let previous = HeldSendScope.current?.entry.readBack.guardOutcomes else { return true }
        return !evaluation.guardOutcomes.contains { $0.outcome == .timeout || !previous.contains($0) }
    }

    /// Only fresh inputs retry a failed policy read; retained grants remain retired after recovery (#1028).
    func inputPolicyGeneration(for target: String) -> TargetPolicyGeneration {
        try? requirePolicy()
        try? targetPolicy.refreshIfChanged()
        return targetPolicy.snapshot(for: target)
    }

    func sendAuthorized(
        _ text: String, policyGeneration: TargetPolicyGeneration, from device: String,
        expectedBinding: String?, context: ProviderTurnContext?, confirmedHash: String? = nil,
        origin: DeliveryOrigin = .ordinary, classification: DeliveryClassification = .ordinary
    ) async throws -> SendOutcome {
        try await dispatch(text, request: HostDispatchRequest(
            target: policyGeneration.target, device: device, confirmedHash: confirmedHash,
            expectedBinding: expectedBinding ?? policyGeneration.binding, turn: context,
            origin: origin, classification: classification, policyGeneration: policyGeneration
        ))
    }

    /// The draft in a tmux target's prompt (#894), read only, for `haild targets flush`; gated exactly as `escape`.
    public func promptDraft(_ id: String) async throws -> TmuxPromptDraft {
        let binding = try await controlBinding(id)
        let (adapter, name) = try await flushAdapter(id)
        return try await adapter.promptDraft(name, binding: binding)
    }
    /// Clears `draft` from a tmux target's prompt if it is still there (#894): `End` and one `BSpace` per character,
    /// never `Escape`. Gated exactly as `escape`, and checked again here, after the owner confirmed what was shown.
    public func flushPrompt(_ id: String, expecting draft: TmuxPromptDraft) async throws -> TmuxFlushResult {
        let binding = try await controlBinding(id)
        let (adapter, name) = try await flushAdapter(id)
        return try await adapter.flushPrompt(name, binding: binding, expecting: draft)
    }
    /// The binding a safety control (Escape, a prompt flush) may act under: the target is allowed, bound, not rebound
    /// and not locked; lockdown and an unusable policy refuse. Not content delivery, so the confirm tier allows it.
    private func controlBinding(_ id: String) async throws -> String {
        try requireSendPreflight()
        let listed = try await listed(id)
        guard let allowed = policy.targets[id] else { throw HostError.denied(.notAllowed(id)) }
        guard let binding = listed.binding, !binding.isEmpty else { throw HostError.denied(.unbound(id)) }
        guard allowed.binding == binding else { throw HostError.denied(.rebound(id)) }
        guard allowed.tier != .locked else { throw HostError.denied(.locked(id)) }
        return binding
    }
    private func flushAdapter(_ id: String) async throws -> (TmuxAdapter, String) {
        let (adapter, name) = try await registry.resolve(id)
        guard let tmux = adapter as? TmuxAdapter else {
            throw AdapterError.deliveryFailed("a prompt flush is for tmux targets only")
        }
        return (tmux, name)
    }
    /// The policy as stored now, for a device's target list: a CLI `targets allow` (another process) is
    /// seen without a restart (#386). Nil when the stored policy cannot be trusted, so the list fails closed.
    public func refreshedPolicy() -> Policy? {
        do { try refreshPolicy() } catch { return nil }
        return policy
    }
    /// A trusted local scope. Consumer return always ends capture; no listener path calls this API.
    public func withObservedSession<Result: Sendable>(
        target: String, configuration: ProviderObservedSession.Configuration = .init(),
        operation: @escaping @Sendable (ProviderObservedSession) async throws -> Result
    ) async throws -> Result {
        guard case .contextual = configuration.input.deliveryMode else {
            throw ProviderObservedSessionError.legacyInputUnsupported
        }
        guard configuration.pollInterval > .zero, configuration.pollInterval <= .seconds(1),
              (1...ProviderEventLimits.maxBufferedEvents).contains(configuration.maxQueuedEvents),
              (1...4_194_304).contains(configuration.maxQueuedTextBytes) else {
            throw ProviderContractError.invalidCapacity
        }
        let (binding, lease) = try await openObservation(target, hostID: configuration.hostID)
        let cleanup = ObservationCleanup(lease)
        defer { cleanup.cancel() }
        let owner = try ProviderObservedSession(host: self, binding: binding, config: configuration, cleanup: cleanup)
        return try await withTaskCancellationHandler {
            try await owner.run(lease, operation: operation)
        } onCancel: { cleanup.cancel(stopping: true); Task { await owner.stop() } }
    }

    /// Host-local acquisition only. No caller-supplied session binding or cached capture grant.
    package func openObservation(
        _ id: String, hostID: String
    ) async throws -> (ProviderSessionBinding, ProviderObservation) {
        let target = try await captureListing(id)
        guard let sessionID = target.binding else { throw ProviderObservedSessionError.captureDenied }
        let binding = try ProviderSessionBinding(hostID: hostID, providerID: target.info.kind,
                                                targetID: id, sessionID: sessionID)
        let lease = try await registry.observe(binding)
        do {
            // Startup may suspend through revocation, cancellation or replacement.
            try await validateObservation(binding)
            return (binding, lease)
        } catch {
            lease.cancel()
            throw error
        }
    }

    package func validateObservation(_ binding: ProviderSessionBinding) async throws {
        let target = try await captureListing(binding.targetID)
        guard target.binding == binding.sessionID, target.info.kind == binding.providerID else {
            throw ProviderObservedSessionError.captureDenied
        }
    }

    private func captureListing(_ id: String) async throws -> Registry.Listed {
        try Task.checkCancellation()
        let target = try await listed(id)
        try refreshPolicy() // Unlike requirePolicy, every observation check reads current authority.
        try Task.checkCancellation()
        guard evaluator.mayCapture(target: id, binding: target.binding, lockdown: lockdown.isOn) else {
            throw ProviderObservedSessionError.captureDenied
        }
        return target
    }

    private func dispatchListing(_ request: HostDispatchRequest, lineCount: Int) async throws -> Registry.Listed {
        let listed = try await listed(request.target)
        try Task.checkCancellation()
        // Context and capability are checked before consuming confirmation or making an adapter attempt.
        try requireExpectedBinding(request.expectedBinding, for: listed)
        do {
            try await registry.requireInputDelivery(to: request.target, context: request.turn, lineCount: lineCount)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        // Every mode now checks registered shape across an actor hop: never carry cached authority through it.
        try refreshPolicy()
        return listed
    }

    /// Local Herdr sends need the same policy gate as voice sends. Pin the grant from the
    /// refreshed host policy and refuse if a concurrent observer sees a different grant.
    private func pinLocalHerdrPolicy(for listed: Registry.Listed, request: inout HostDispatchRequest) throws {
        guard listed.info.kind == HerdrAdapter.adapterKind, request.policyGeneration == nil,
              request.retained == nil, request.heldScope == nil, request.taskHandoff == nil else { return }
        let generation = targetPolicy.snapshot(for: request.target)
        guard generation.policy == policy.targets[request.target] else {
            throw HostError.denied(.notAllowed(request.target))
        }
        request.policyGeneration = generation
    }

    nonisolated func heldPolicyIsCurrent(_ revision: UUID) -> Bool {
        heldPolicyRevision.withLock { $0 == revision }
    }

    nonisolated func heldSendUnlocked() -> Bool { heldLockdown.withLock { !$0 } }

    private func retireHeldPolicy() { heldPolicyRevision.withLock { $0 = UUID() } }

    private func requireCurrentLine(
        _ delivered: [String], index: Int, policyGeneration: TargetPolicyGeneration?
    ) throws {
        do {
            if let scope = HeldSendScope.current {
                guard scope.selected() else { throw HeldAuthorityError.selectionChanged }
                guard scope.allowed() else { throw HostError.denied(.lockdown) }
            }
            try policyGeneration?.requireCurrent()
            try HeldSendScope.current?.entry.policy.requireCurrent()
            if let scope = HeldSendScope.current, !heldPolicyIsCurrent(scope.entry.policyRevision) {
                throw HeldAuthorityError.policyChanged
            }
        } catch {
            guard !delivered.isEmpty else { throw error }
            throw HostError.partial(delivered: delivered, reason: "target_policy_changed")
        }
        guard index > 0, Task.isCancelled else { return }
        throw preservingPartial(CancellationError(), delivered: delivered)
    }

    private func deliverLine(
        _ line: String, request: HostDispatchRequest, binding: String?, delivered: [String]
    ) async throws {
        do {
            try await HeldPeerScope.requireCurrent()
            HeldSendScope.current?.failure.willHandoff()
            let adapter = try await registry.resolve(request.target).adapter
            let authority = try request.deliveryAuthority(observingPolicy: adapter is HerdrAdapter)
            let handoff = adapter is any LaunchAdmittingDelivery
                ? authority : authority.map(TaskProgressWakeScope.checkedHandoff)
            try await registry.deliver(line, to: request.target, binding: binding, context: request.turn,
                                       authority: handoff)
        } catch {
            var partial = delivered
            // A possibly sent Enter is a handoff, like tmux's existing unverifiable submit outcome.
            if case PolicyRetiredDelivery.possiblySubmitted = error { partial.append(line) }
            throw preservingPartial(error, delivered: partial, policyGeneration: request.policyGeneration)
        }
    }

    private func preservingPartial(
        _ error: any Error, delivered: [String], policyGeneration: TargetPolicyGeneration? = nil
    ) -> any Error {
        guard !delivered.isEmpty else { return error }
        do { try policyGeneration?.requireCurrent() } catch {
            return HostError.partial(delivered: delivered, reason: "target_policy_changed")
        }
        if error is PolicyRetiredDelivery {
            return HostError.partial(delivered: delivered, reason: "target_policy_changed")
        }
        if error is CancellationError {
            return HostError.partial(delivered: delivered, reason: "delivery cancelled")
        }
        if case AdapterError.blockedByDialog(let block) = error {
            return HostError.partial(delivered: delivered, reason: .dialog(block))
        }
        if error is AdapterError { return HostError.partial(delivered: delivered, reason: "\(error)") }
        return HostError.partial(delivered: delivered, reason: "adapter delivery failed")
    }

    private func requireExpectedBinding(_ expectedBinding: String?, for listed: Registry.Listed) throws {
        if let expectedBinding, listed.binding != expectedBinding {
            throw HostError.denied(.rebound(listed.info.id))
        }
    }

    func requirePolicy() throws {
        if policyFailure != nil { try refreshPolicy() }
    }
    /// One store transaction: applied to what is stored now (not this process's snapshot), compiled
    /// before it is written, then adopted here; memory never holds a policy the store does not.
    private func commit(target: String, _ change: (inout Policy) throws -> Void) throws {
        // Retire before store I/O; admission shares this short lock, never the transaction or its validation.
        targetPolicy.retire(target)
        let update: PolicyUpdate
        do {
            update = try store.update { policy in
                try change(&policy)
                _ = try PolicyEvaluator(policy: policy)
            }
        } catch {
            // Unknown transaction phases cannot prove continuous authority, even after a repair.
            // Retire reply permits conservatively; unchanged save failures keep generic confirmations.
            // Reconcile the current view and preserve the original transaction diagnostic.
            replyPublicationAuthority.invalidate()
            _ = try? refreshPolicy()
            throw error
        }
        let compiled: PolicyEvaluator
        do {
            compiled = try PolicyEvaluator(policy: update.policy)
        } catch {
            revokeAuthority()
            retireHeldPolicy()
            targetPolicy.update(nil)
            policyFailure = "\(error)"
            throw error
        }
        revokeAuthority()
        retireHeldPolicy()
        targetPolicy.update(update.policy)
        policy = update.policy
        evaluator = compiled
        if let failure = update.durabilityFailure { throw failure }
    }
    private func refreshPolicy() throws {
        do {
            let tracking = store as? any PolicyChangeTracking
            let read = try tracking?.loadStable(comparedTo: targetPolicy.appliedPolicy)
            let next = try read?.policy ?? store.load()
            let compiled = try PolicyEvaluator(policy: next)
            if next != policy { revokeAuthority(); retireHeldPolicy() }
            targetPolicy.update(next, retiring: read?.changedTargets ?? [])
            policy = next
            evaluator = compiled
            policyFailure = nil
        } catch {
            revokeAuthority()
            retireHeldPolicy()
            targetPolicy.update(nil)
            policyFailure = "\(error)"
            throw HostError.policyUnavailable("\(error)")
        }
    }
    private func listed(_ id: String) async throws -> Registry.Listed {
        // One refresh gives both the target and its binding; two calls could straddle another refresh.
        let listing = try await registry.listing()
        guard let listed = listing.first(where: { $0.info.id == id }) else {
            let kind = String(id.prefix { $0 != ":" })
            if let reason = await registry.lastFailures[kind] {
                throw HostError.adapterUnavailable(kind: kind, reason: reason)
            }
            throw HostError.unknownTarget(id)
        }
        return listed
    }
    private func issue(_ request: DeliveryRequest, reason: String, evaluation: PolicyEvaluation) -> ReadBack {
        let now = requestNow()
        pending = pending.filter { now - $0.value < window }
        let hash = request.confirmationHash
        pending[hash] = now
        while pending.count > Self.pendingLimit,
              let oldest = pending.min(by: { $0.value < $1.value }) {
            pending[oldest.key] = nil
        }
        HeldReadBackEvidence.current?.record(
            readBackHash: hash, revision: heldPolicyRevision.withLock { $0 }, expires: now + heldNoticeWindow,
            reasons: heldReasons(reason, evaluation: evaluation),
            rules: evaluation.guardOutcomes.map {
                HeldRequestRule.wireRule(
                    for: $0.name, isBuiltIn: policy.guardPatterns == DangerousPatternGuard.defaults
                )
            }
        )
        return ReadBack(reason: reason, guardHits: evaluation.guardOutcomes.map(\.name),
                        guardOutcomes: evaluation.guardOutcomes, lines: request.lines, hash: hash)
    }
    private func heldReasons(_ reason: String, evaluation: PolicyEvaluation) -> [HeldRequestReason] {
        var reasons: [HeldRequestReason] = []
        if evaluation.guardOutcomes.contains(where: { $0.outcome == .match }) { reasons.append(.ruleMatch) }
        if evaluation.guardOutcomes.contains(where: { $0.outcome == .timeout }) { reasons.append(.guardTimeout) }
        if reason == "confirm tier" { reasons.append(.confirmTier) }
        if reason == "rate_limited" { reasons.append(.rateLimited) }
        return reasons
    }
    /// True once for a hash this host issued, still within the window, for exactly this request; then it
    /// is forgotten. Anything else (unknown, expired, already used, other utterance) confirms nothing, and
    /// a hash presented with the wrong utterance is left for the right one: it cannot be burnt by a guess.
    private func consume(_ hash: String?, for request: DeliveryRequest) -> Bool {
        guard let hash, hash == request.confirmationHash,
              let issued = pending.removeValue(forKey: hash) else {
            return false
        }
        return requestNow() - issued < window
    }
    /// The synchronized invalidation is the reply revocation boundary. A completed policy/lockdown
    /// mutation has invalidated every earlier permit; publication already inside its gate finishes first.
    func revokeAuthority() {
        heldLockdown.withLock { $0 = lockdown.isOn }
        replyPublicationAuthority.invalidate()
        (pending, policyRevision) = ([:], UUID())
    }

    /// The sanitized lines under this ingress's caps: a local dispatch's, a framed paste's, or the host's own.
    private func sanitizedLines(_ text: String, classification: DeliveryClassification) throws -> [String] {
        do {
            let policy = Self.localDispatchIngress ? dispatchSanitizing
                : classification == .framedPaste ? pasteSanitizing : sanitizing
            return try Sanitizer.sanitize(text, policy: policy)
        } catch let error as SanitizeError {
            throw HostError.refused(error)
        }
    }

    /// A framed paste (#608) is screened, not guarded: the guard reads only its spoken part (returned), and the paste
    /// body's matches become a validation flag on the block, under the policy this dispatch evaluates. Nil otherwise.
    private func screenPaste(_ lines: inout [String], classification: DeliveryClassification) throws -> [String]? {
        guard classification == .framedPaste else { return nil }
        let screened = try PastedContent.screen(lines, with: evaluator, spoken: sanitizing)
        lines = screened.lines
        return screened.guardLines
    }
}

/// Per-target generations survive unrelated writes; revocation and sink admission share this lock (#1028).
final class TargetPolicyAuthority: Sendable {
    private struct State {
        var generation: UInt64 = 0
        var policy: Policy?
        var targets: [String: UInt64] = [:]
        var retiring: Set<String> = []
    }
    private let state = Mutex(State())
    // No observation differs from a successful observation of an absent policy file.
    private let observation = Mutex<PolicyObservation?>(nil)
    private let store: any PolicyStore

    init(store: any PolicyStore) { self.store = store }

    var appliedPolicy: Policy? { state.withLock { $0.policy } }

    /// File I/O uses a separate lock, never the compare-and-admit lock. Daemon transactions do not hold
    /// this lock while persisting, so unrelated segment admission can continue during a suspended write.
    func refreshIfChanged() throws {
        guard let tracking = store as? any PolicyChangeTracking else { return }
        try observation.withLock { observed in
            do {
                let location = try tracking.observation()
                if let observed, observed == location { return }
                // First creation has no directory identity to retain; an observed directory must stay the same.
                if let directory = observed?.directory, directory != location.directory {
                    throw HostError.policyUnavailable("policy_directory_changed")
                }
                let read = try tracking.loadStable(after: location, comparedTo: appliedPolicy)
                _ = try PolicyEvaluator(policy: read.policy)
                apply(read.policy, completingWrite: false, retiring: read.changedTargets)
                observed = read.observation
            } catch {
                apply(nil, completingWrite: false)
                observed = nil
                throw HostError.policyUnavailable("\(error)")
            }
        }
    }

    /// Removing the grant also refuses fresh snapshots until the transaction has been adopted.
    func retire(_ target: String) {
        observation.withLock { _ in
            state.withLock { state in
                state.generation += 1
                state.targets[target] = nil
                state.retiring.insert(target)
            }
        }
    }

    func update(_ policy: Policy?, retiring changedTargets: Set<String> = []) {
        observation.withLock { observed in
            // An actor read/transaction may predate a concurrent observation; never cache its stamp for that view.
            if state.withLock({ $0.policy != policy }) { observed = nil }
            apply(policy, completingWrite: true, retiring: changedTargets)
        }
    }

    private func apply(_ policy: Policy?, completingWrite: Bool, retiring changedTargets: Set<String> = []) {
        state.withLock { state in
            if completingWrite { state.retiring.removeAll() }
            state.generation += 1
            var generations: [String: UInt64] = [:]
            for (target, allowed) in policy?.targets ?? [:] where !state.retiring.contains(target) {
                let unchanged = state.policy?.targets[target] == allowed
                generations[target] = unchanged ? state.targets[target] ?? state.generation : state.generation
            }
            // A restored final grant cannot resurrect a generation revoked by an earlier read.
            for target in changedTargets where generations[target] != nil { generations[target] = state.generation }
            state.targets = generations
            state.policy = policy
        }
    }

    func snapshot(for target: String) -> TargetPolicyGeneration {
        state.withLock { state in
            TargetPolicyGeneration(authority: self, target: target, generation: state.targets[target],
                                   policy: state.policy?.targets[target])
        }
    }

    fileprivate func performIfCurrent<Result>(
        _ expected: TargetPolicyGeneration, operation: () throws -> Result
    ) rethrows -> Result? {
        try state.withLock { state in
            guard let generation = expected.generation, state.targets[expected.target] == generation else { return nil }
            return try operation()
        }
    }
}

struct TargetPolicyGeneration: Sendable {
    fileprivate let authority: TargetPolicyAuthority
    let target: String
    fileprivate let generation: UInt64?
    fileprivate let policy: TargetPolicy?
    var binding: String? { policy?.binding }
    var wasGranted: Bool { generation != nil }

    func isSameGeneration(as other: TargetPolicyGeneration) -> Bool {
        authority === other.authority && target == other.target && generation == other.generation
    }

    var deliveryAuthority: DeliveryAuthority {
        DeliveryAuthority {
            guard performIfCurrent({ true }) == true else { throw HostError.denied(.notAllowed(target)) }
        }
    }

    func performIfCurrent<Result>(_ operation: () throws -> Result) rethrows -> Result? {
        try authority.performIfCurrent(self, operation: operation)
    }

    /// Admission calls this in the gate's own turn; failures retire grants before its normal refusal check.
    func observePolicy() { try? authority.refreshIfChanged() }

    func requireCurrent() throws {
        try authority.refreshIfChanged()
        guard performIfCurrent({ true }) == true else { throw HostError.denied(.notAllowed(target)) }
    }
}

extension SanitizePolicy {
    /// This policy with the larger of its own and `cap`'s length caps; the newline rule and line count stay.
    func widened(to cap: SanitizePolicy) -> SanitizePolicy {
        var policy = self
        policy.maxCharacters = max(maxCharacters, cap.maxCharacters)
        policy.maxUTF8Bytes = max(maxUTF8Bytes, cap.maxUTF8Bytes)
        return policy
    }
}

/// Mick's decision (#608): a paste is screened, not guarded. Guarded words inside it do not stop delivery. They are
/// named in an advisory validation note right after the begin marker, outside the body, so the receiving session
/// knows what the paste contains. The spoken request is still guarded exactly as on its own. A paste is never
/// executed or treated as a command: it reaches only agent sessions, as shell-inert data inside its block.
extension PastedContent {
    struct Screened: Equatable {
        /// The framed line, with the validation note when anything matched.
        var lines: [String]
        /// The spoken request's sanitized lines, for the guard; empty for a paste on its own.
        var guardLines: [String]
    }

    /// Bytes every framed line keeps free for the validation note (#635 review), which `flagged` never exceeds.
    static let validationReserve = 160

    /// Splits the one sanitized framed line into its spoken part and paste body, guards the former's sanitized form
    /// under `spoken`, and screens the latter. Anything that does not parse as a frame from `frame` is refused.
    static func screen(_ lines: [String], with evaluator: PolicyEvaluator, spoken: SanitizePolicy) throws -> Screened {
        guard lines.count == 1, let parts = parts(of: lines[0]) else {
            throw HostError.refused(.hiddenCharacters("unreadable paste frame"))
        }
        let guardLines: [String]
        do {
            guardLines = parts.spoken.isEmpty ? [] : try Sanitizer.sanitize(parts.spoken, policy: spoken)
        } catch let error as SanitizeError {
            throw HostError.refused(error)
        }
        let body = parts.body.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).map(String.init)
        return Screened(lines: [flagged(lines[0], evaluator.pasteFlags(in: body))], guardLines: guardLines)
    }

    /// The decoded body and the spoken request of a line from `frame`. The body ends at the first end marker after
    /// the notice: it holds no raw `-`, so it cannot contain one.
    static func parts(of line: String) -> (spoken: String, body: String)? {
        guard let token = token(of: line), let start = line.range(of: " " + notice(token) + " "),
              let stop = line.range(of: " " + end(token), range: start.upperBound..<line.endIndex) else { return nil }
        let inner = String(line[start.upperBound..<stop.lowerBound])
        guard let body = try? JSONDecoder().decode(String.self, from: Data("\"\(inner)\"".utf8)) else { return nil }
        let rest = line[stop.upperBound...]
        if rest.isEmpty { return ("", body) }
        guard rest.hasPrefix(" \(request) ") else { return nil }
        return (String(rest.dropFirst(request.count + 2)), body)
    }

    /// The line with a validation note after the begin marker: `Validation: contains <rules>.` for rules that match,
    /// and `Validation: not fully checked: <rules>.` for rules that ran out of budget, so an unchecked paste never
    /// looks like a clean one (#635 review). Rule names are reduced to plain ASCII words of at most 40 characters, so
    /// a policy file cannot add markup or shell syntax, and the note stays within `validationReserve`. A clause whose
    /// names do not all fit ends in its own "and more"; a clause with no printable name still appears ("contains
    /// unnamed rules", "not fully checked"), so a matched or unchecked rule never leaves the paste looking clean.
    static func flagged(_ line: String, _ flags: (matched: [String], unchecked: [String])) -> String {
        guard !flags.matched.isEmpty || !flags.unchecked.isEmpty, let token = token(of: line) else { return line }
        // Plain words: allowed characters only, runs of spaces collapsed (a name left as spaces counts as unnamed).
        let plain = { (names: [String]) in
            names.map { name in
                let kept = String(name.unicodeScalars.filter(isPlainNameScalar).map(Character.init))
                return String(kept.split(separator: " ").joined(separator: " ").prefix(40))
                    .trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
        }
        let names = NoteNames(matched: plain(flags.matched), unchecked: plain(flags.unchecked),
                              matchedCount: flags.matched.count, uncheckedCount: flags.unchecked.count)
        var shown = names
        (shown.matched, shown.unchecked) = ([], [])
        for (index, name) in (names.matched + names.unchecked).enumerated() {
            var next = shown
            if index < names.matched.count { next.matched.append(name) } else { next.unchecked.append(name) }
            guard note(next, of: names).utf8.count <= validationReserve else { break }
            shown = next
        }
        let begin = begin(token)
        return begin + " " + note(shown, of: names) + line.dropFirst(begin.count + 1)
    }

    struct NoteNames {
        var matched: [String]
        var unchecked: [String]
        /// Every rule in the clause, named or not, so an unnamed one still counts towards "and more".
        var matchedCount: Int
        var uncheckedCount: Int
    }

    /// `shown` out of `all`: each clause lists its shown names and ends in its own "and more" when it holds any back.
    private static func note(_ shown: NoteNames, of all: NoteNames) -> String {
        func list(_ names: [String], named: [String], count: Int, none: String) -> String {
            guard !named.isEmpty else { return none }
            let shown = names.isEmpty ? "rules" : names.joined(separator: ", ")
            return shown + (names.count < count ? ", and more" : "")
        }
        var parts: [String] = []
        if all.matchedCount > 0 {
            parts.append("contains " + list(shown.matched, named: all.matched, count: all.matchedCount,
                                            none: "unnamed rules"))
        }
        if all.uncheckedCount > 0 {
            let label = parts.isEmpty ? "not fully checked" : "Not fully checked"
            let names = list(shown.unchecked, named: all.unchecked, count: all.uncheckedCount, none: "")
            parts.append(all.unchecked.isEmpty ? label : label + ": " + names)
        }
        return "Validation: " + parts.joined(separator: ". ") + ". "
    }

    /// The 16-hex token of a line that starts with a begin marker, else nil.
    static func token(of line: String) -> String? {
        let prefix = begin("")
        guard line.hasPrefix(prefix) else { return nil }
        let token = line.dropFirst(prefix.count).prefix(17)
        guard token.count == 17, token.last == " ", token.dropLast().allSatisfy(\.isHexDigit) else { return nil }
        return String(token.dropLast())
    }

    private static func isPlainNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || " _.-".unicodeScalars
            .contains(scalar))
    }
}
