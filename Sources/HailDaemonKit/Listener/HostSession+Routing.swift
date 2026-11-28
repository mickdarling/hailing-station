import Foundation
import HailProtocol

// The phone frame and local dispatch ingress paths share one handoff-and-commit boundary here.
// swiftlint:disable file_length

/// Both ingress paths share one lease, permit, handoff and commit; they differ only in how they report it.
enum HostDeliveryOutcome: Sendable, Equatable {
    /// Handed off; `request`, when present, is this connection's committed reply owner.
    /// The local peer wrapper still verifies connection liveness before returning a handoff to its caller.
    case delivered(request: UUID?)
    case confirmationRequired
    case held(RequestHeld)
    case holdAdmissionRefused
    /// The connection selected another target while this input was suspended; nothing was handed off.
    case selectionChanged
    /// The target may have received the text, but no reply ownership survived the handoff.
    case unowned(String)
    case refused(ErrorCode, String)
    case blockedByDialog(DialogBlock, earlierDelivered: Int)
    /// The target's input already holds unsent text (#894): nothing was handed off. Its own name and plain reason,
    /// never the text; on the wire it is still `not_allowed`, so the protocol is unchanged.
    case inputPending(reason: String)

    static let inputPendingReason = "the target's input already holds unsent text"
}

/// Fixed daemon safety wording; neither this notice nor a restart grants target authority.
enum AmbientSessionChange {
    static let notice = "The voice target's session changed. Reconnecting."
    static let stopped = "ambient stopped: target session changed"
}

/// One input's reply owner. A contextual adapter receives `context` with the text. A host-minted ambient reference on
/// a legacy adapter (#230) is recorded host-side only: the text goes the legacy way, pinned to the recorded binding.
struct HostReplyOwnership {
    let context: ProviderTurnContext
    let contextual: Bool
}

extension HostSession {
    /// Tighten final delivery authority checks at the adapter handoff.
    @TaskLocal static var deliveryPeer: ReplyTransportPermit?

    /// The opaque reply reference `WebSocketListener.dispatchAmbient` minted for one ambient handoff and wrote into
    /// that prompt's reply block (#230), bound only for the duration of that dispatch. On a legacy adapter only, it
    /// names the request record this session mints for its own connection, selection generation and exact target
    /// binding; a contextual adapter ignores it and keeps its own out-of-band context id. It is a routing
    /// handle, not origin evidence, and nothing a client or the local socket sends can set it.
    @TaskLocal static var ambientReplyReference: UUID?

    /// True only inside `WebSocketListener.dispatchAmbient` (#370): this handoff is the streaming device's own
    /// ambient input, so a delivered handoff makes this connection its target's last input device. The local
    /// socket's `dispatch` kind and `haild rightyo --reply-to` never set it.
    @TaskLocal static var ambientInputDispatch = false

    /// The stream's immutable admission authority, separate from unrelated task-progress contributions.
    @TaskLocal static var ambientDeliveryStages: RetainedDeliveryStages?

    /// The originating session negotiated held requests; host evaluation may retain rate-limit read-backs.
    @TaskLocal static var ambientHeldRequests = false

    func route(_ admitted: consuming AdmittedFrame, version: Int) async -> HostSessionResult {
        switch consume admitted {
        case .input(let input):
            return await deliver(input, version: version)
        case .control(let control):
            return await route(control, version: version)
        case .nonFinalText:
            return failure(.malformed, "only final text can be delivered", close: false, version: version)
        case .untargetedText:
            return failure(.notAllowed, "select the destination before speaking", close: false, version: version)
        case .lockedDownPaste:
            return failure(.lockdown, "target action was refused", close: false, version: version)
        case .refusedPaste(let reason):
            return failure(pasteRefusal(.malformed), reason, close: false, version: version)
        case .audio(let audio, let target):
            return await ambient(audio, target: target, version: version)
        case .unsupported:
            return failure(.unauthorized, "terminal action is not authorized", close: false, version: version)
        }
    }

    /// Ambient segments never reach `HailHost.send`; the gate hands admitted bytes to its injected sink. A stream
    /// that took listening over from another device (#366) is told so, if this device advertised that it can hear it.
    private func ambient(_ audio: AudioPayload, target: String?, version: Int) async -> HostSessionResult {
        guard let gate = authorizer.ambientAudio else {
            return failure(.unauthorized, "terminal action is not authorized", close: false, version: version)
        }
        // A stream this segment opens keeps the selection generation it opened on (#636).
        let selection = AmbientSelection(target: selectedTarget, generation: selectionGeneration)
        let retained = ambientPolicyGeneration
        let opening = audio.sequence == 0 && audio.streamID != ambientPolicyStream
        let resolvedTarget = gate.target ?? selection.target
        // Refresh before minting an opening grant; the gate still rechecks after the actor hop (#1028).
        if opening, let resolvedTarget { host.targetPolicy.snapshot(for: resolvedTarget).observePolicy() }
        let policyGeneration = resolvedTarget.map { host.targetPolicy.snapshot(for: $0) }
        var binding: String?
        if opening, let resolvedTarget, target == resolvedTarget, selection.target == resolvedTarget,
           AmbientAudioGate.hasAmbientShape(audio), let policyGeneration, policyGeneration.wasGranted {
            let outcome = await resolveAmbientOpening(
                target: resolvedTarget, selection: selection, generation: policyGeneration, version: version
            )
            if let refusal = outcome.refusal {
                ambientPolicyGeneration = retained
                return refusal
            }
            binding = outcome.binding
            // A child can refuse startup before admission returns; its error belongs to this attempt's grant.
            ambientPolicyGeneration = policyGeneration
        }
        switch await gate.admission(
            audio, frameTarget: target, selection: selection, connection: connectionID, device: peerDeviceKind,
            policyGeneration: policyGeneration, binding: binding
        ) {
        case .admitted:
            if opening { ambientPolicyStream = audio.streamID }
            return HostSessionResult(frames: [])
        case .tookOver(let from):
            ambientPolicyGeneration = policyGeneration
            ambientPolicyStream = audio.streamID
            return ambientTakeOver(from: from, version: version)
        case .refused(let code, let message):
            // Answer under the refused attempt's grant, then preserve any older child's retained authority.
            defer { if opening { ambientPolicyGeneration = retained } }
            return failure(code, message, close: false, version: version)
        }
    }

    private func resolveAmbientOpening(
        target: String, selection: AmbientSelection, generation: TargetPolicyGeneration, version: Int
    ) async -> (binding: String?, refusal: HostSessionResult?) {
        guard (try? RightyoInputConsumer.validateTarget(target)) != nil else {
            return (nil, failure(.notAllowed, "ambient target identifier is not valid", close: false, version: version))
        }
        // Resolve once for this admission, against the original owner grant; never use a startup hint.
        let resolved = await ambientBinding(generation)
        guard selection == AmbientSelection(target: selectedTarget, generation: selectionGeneration) else {
            return (nil, failure(.notAllowed, AmbientAudioGate.reselectedMessage, close: false, version: version))
        }
        guard let binding = resolved.binding else {
            // Build this refusal under the opening grant without replacing an older child's authority.
            ambientPolicyGeneration = generation
            return (nil, ambientBindingRefusal(changed: resolved.changed, version: version))
        }
        return (binding, nil)
    }

    private func ambientBindingRefusal(changed: Bool, version: Int) -> HostSessionResult {
        guard changed else {
            return failure(.notAllowed, "ambient target is not allowed — run haild targets allow on the Mac",
                           close: false, version: version)
        }
        return ambientSessionChanged(version: version)
    }

    private func ambientSessionChanged(version: Int) -> HostSessionResult {
        // The peer awaits each frame of this response batch in order; no target voice authority is acquired.
        var frames: [Frame] = []
        if peerCapabilities.contains(RequestRefusals.capability) {
            frames.append(response(.error(code: .voiceRouteRefused, message: AmbientSessionChange.notice),
                                   version: version))
        }
        frames.append(response(.error(code: .notAllowed, message: AmbientSessionChange.stopped), version: version))
        return HostSessionResult(frames: frames)
    }

    private func ambientTakeOver(from: String?, version: Int) -> HostSessionResult {
        guard peerCapabilities.contains(AmbientTakeOver.capability) else { return HostSessionResult(frames: []) }
        return HostSessionResult(frames: [response(.ambientMovedHere(from: from), version: version)])
    }

    /// One live listing for one opening grant. Admission still compares that original generation atomically.
    private func ambientBinding(_ generation: TargetPolicyGeneration) async -> (binding: String?, changed: Bool) {
        let listing = try? await host.registry.listing()
        guard generation.wasGranted, let listed = listing?.first(where: { $0.info.id == generation.target }),
              listed.info.alive, let binding = listed.binding, !binding.isEmpty else { return (nil, false) }
        guard binding == generation.binding else {
            // Retired or unreadable authority keeps its existing refusal, rather than suggesting a retry.
            return (nil, generation.performIfCurrent { true } == true)
        }
        return (binding, false)
    }

    private func deliver(_ input: consuming AuthorizedInput, version: Int) async -> HostSessionResult {
        // A request that carried a paste (#608) and was refused as not allowed or malformed is answered with
        // `paste_refused` to a device that takes request refusals, so it ends that request and keeps the connection;
        // the message is the plain reason. Lockdown, rate limits and unknown targets keep their own codes, as for
        // spoken text. Spoken text alone, and any device without the capability, is answered as before.
        let target = input.target
        let carriesPaste = input.carriesPaste, takesRefusals = peerCapabilities.contains(RequestRefusals.capability)
        let refusal: (ErrorCode) -> ErrorCode = { code in
            Self.refusalCode(code, carriesPaste: carriesPaste, takesRequestRefusals: takesRefusals)
        }
        // A phone's own final text frame (tap-to-talk) is input from this device (#370).
        switch await deliver(input, recordsLastInput: true) {
        case .delivered:
            return HostSessionResult(frames: [])
        case .held, .holdAdmissionRefused, .confirmationRequired:
            let message = "target requires confirmation at the Mac"
            return failure(refusal(.notAllowed), message, close: false, version: version)
        case .selectionChanged:
            return failure(refusal(.notAllowed), "request destination changed", close: false, version: version)
        case .unowned(let message):
            // Handed off, but with no reply owner: not a refusal of the request, answered as for spoken text.
            return failure(.notAllowed, message, close: false, version: version)
        case .refused(let code, let message):
            return failure(refusal(code), message, close: false, version: version)
        case .blockedByDialog(let block, let earlier):
            let name = await dialogTargetName(target)
            let message = DialogDeliveryNotice(block: block, earlierDelivered: earlier).message(target: name)
            return failure(refusal(.notAllowed), message, close: false, version: version)
        case .inputPending(let reason):
            return failure(refusal(.notAllowed), reason, close: false, version: version)
        }
    }

    /// Lease, permit, capacity, lifetime and generation checks, then `HailHost.send` with its sanitizer,
    /// shape and policy gates; only a successful complete handoff commits the request record. The input
    /// type is the authorization proof: nothing reaches the host that the session's authorizer did not
    /// allow, and the proof is consumed here, so one decision admits exactly one handoff.
    ///
    /// `recordsLastInput` (the phone's text path) or an ambient dispatch (`ambientInputDispatch`) makes a delivered
    /// handoff this connection's last input to the target (#370), recorded in the same actor turn that confirmed
    /// the captured selection. A refused, unconfirmed or ownerless handoff records nothing.
    func deliver(_ input: consuming AuthorizedInput, recordsLastInput: Bool = false) async -> HostDeliveryOutcome {
        let ambient = Self.ambientInputDispatch
        let origin: DeliveryOrigin = ambient ? .ambient : .ordinary
        let peer = Self.deliveryPeer
        let recordsInput = recordsLastInput || ambient
        guard admitsInput(to: input.target) else {
            return .refused(.notAllowed, "select the destination before speaking")
        }
        // Local dispatch's final selection check relies on no suspension before this snapshot.
        let generation = selectionGeneration
        let takesHolds = ambient && peerCapabilities.contains(HeldRequests.capability)
        let evidence = HeldReadBackEvidence()
        do {
            try await host.requireSendPreflight()
            try input.policyGeneration.requireCurrent()
            try requireAmbientAdmission(input)
            let owner = try await replyOwnership(for: input, generation: generation)
            // Legacy generic input has no retained record, so the captured selection is checked here and
            // again after the handoff; a caller outside the peer's serialized receive loop can race `select`.
            guard retainsDeliverySelection(input.target, owner: owner, generation: generation) else {
                return .selectionChanged
            }
            let outcome = try await Self.$ambientHeldRequests.withValue(takesHolds) {
                try await HeldReadBackEvidence.$current.withValue(evidence) {
                    try await send(input, owner: owner, origin: origin)
                }
            }
            switch outcome {
            case .delivered:
                return handedOff(input.target, owner: owner, generation: generation,
                                 recordsInput: recordsInput, peer: peer)
            case .needsConfirmation(let readBack):
                if let owner { dropUncommitted(owner.context.id) }
                guard ambient else { return .confirmationRequired }
                guard takesHolds else {
                    await host.cancel(readBack.hash)
                    return .confirmationRequired
                }
                return await hold(input, owner: owner, generation: generation, readBack: readBack, evidence: evidence)
            }
        } catch {
            HeldSendScope.current?.failure.record(error)
            return deliveryRefusal(error)
        }
    }

    private func retainsDeliverySelection(_ target: String, owner: HostReplyOwnership?, generation: UUID) -> Bool {
        guard selects(target, generation: generation) else {
            if let owner { dropUncommitted(owner.context.id) }
            return false
        }
        return true
    }

    /// A queued ambient request cannot acquire a replacement grant, even just to issue a read-back.
    private func requireAmbientAdmission(_ input: borrowing AuthorizedInput) throws {
        if let admitted = Self.ambientDeliveryStages?.generation,
           !admitted.isSameGeneration(as: input.policyGeneration) {
            throw HostError.denied(.notAllowed(input.target))
        }
    }

    // Immutable authority snapshot plus same-evaluation evidence.
    private func hold(
        _ input: borrowing AuthorizedInput, owner: HostReplyOwnership?, generation: UUID, readBack: ReadBack,
        evidence: HeldReadBackEvidence
    ) async -> HostDeliveryOutcome {
        let scope = HeldSendScope.current
        // Evaluate first: a full store must never prevent a deliverable request from reaching its target.
        let reservation: UUID?
        if scope == nil {
            guard let slot = await host.heldRequests.reserve(connection: connectionID) else {
                await host.cancel(readBack.hash)
                return .holdAdmissionRefused
            }
            reservation = slot
        } else { reservation = nil }
        let entry = HeldRequestEntry(
            id: scope?.entry.id ?? UUID(), connection: connectionID, text: input.text,
            target: input.target, binding: owner?.context.binding.sessionID ?? input.expectedBinding ?? "",
            selection: generation, policy: input.policyGeneration, reference: Self.ambientReplyReference,
            route: Self.voiceRouted, readBack: readBack, evidence: evidence.value,
            previous: scope?.entry, expires: requestClock() + host.heldNoticeWindow,
            noticeWindow: host.heldNoticeWindow
        )
        guard let notice = await host.heldRequests.hold(entry, reservation: reservation) else {
            return .holdAdmissionRefused
        }
        return .held(notice)
    }

    private func dialogTargetName(_ target: String) async -> String {
        #if os(macOS)
        if let name = authorizer.voiceRoutes?.route(for: target)?.name { return name }
        #endif
        return (try? await host.targets().first { $0.id == target }?.name) ?? "the target"
    }

    private func deliveryRefusal(_ error: any Error) -> HostDeliveryOutcome {
        switch error {
        case AdapterError.deliveryFailed(let message) where message == PastedContent.agentOnlyRefusal:
            // The tmux pane was not running an agent (#608): said plainly, as a paste refusal the device keeps.
            return .refused(.notAllowed, PastedContent.agentOnlyRefusal)
        case AdapterError.blockedByDialog(let block):
            return .blockedByDialog(block, earlierDelivered: 0)
        case HostError.partial(let delivered, .dialog(let block)):
            return .blockedByDialog(block, earlierDelivered: delivered.count)
        case AdapterError.inputPending:
            // Unsent input (#894) keeps its own refusal apart from policy, lockdown and rebind refusals.
            return .inputPending(reason: HostDeliveryOutcome.inputPendingReason)
        default:
            return .refused(deliveryCode(error), "target action was refused")
        }
    }

    /// After a complete handoff, with no suspension: commit the owner's record, or recheck the captured selection for
    /// legacy generic input. Only a `.delivered` outcome records the last input device (#370).
    private func handedOff(
        _ target: String, owner: HostReplyOwnership?, generation: UUID, recordsInput: Bool,
        peer: ReplyTransportPermit?
    ) -> HostDeliveryOutcome {
        let outcome = commitHandoff(target, owner: owner, generation: generation,
                                    recordsInput: recordsInput, peer: peer)
        guard HailHost.localDispatchIngress, case .unowned = outcome, let peer,
              peer.performIfCurrent({ true }) != true else { return outcome }
        // Preserve the local peer wrapper's connectionLost result after a completed adapter handoff.
        // This ownerless marker commits no authority or last-input; the retired peer cannot return it as success.
        return .delivered(request: nil)
    }

    private func commitHandoff(
        _ target: String, owner: HostReplyOwnership?, generation: UUID, recordsInput: Bool,
        peer: ReplyTransportPermit?
    ) -> HostDeliveryOutcome {
        if let owner {
            return commit(owner.context, generation: generation, recordsInput: recordsInput, peer: peer)
        }
        guard selects(target, generation: generation) else { return .unowned("request destination changed") }
        let record = {
            if recordsInput { self.recordLastInput(to: target, generation: generation) }
            return true
        }
        guard peer.map({ $0.performIfCurrent(record) == true }) ?? record() else {
            return .unowned("reply authority changed")
        }
        if recordsInput { didNoteLastInput() }
        return .delivered(request: nil)
    }

    /// The captured selection authority: still negotiated, same selection generation, and a target the selection
    /// covers (the selected target, or a voice route while a route is selected, #636).
    private func selects(_ target: String, generation: UUID) -> Bool {
        guard case .ready = state else { return false }
        return generation == selectionGeneration && covers(target)
    }

    private func commit(
        _ context: ProviderTurnContext, generation: UUID, recordsInput: Bool, peer: ReplyTransportPermit?
    ) -> HostDeliveryOutcome {
        guard selects(context.binding.targetID, generation: generation), var request = replyRequests[context.id] else {
            dropUncommitted(context.id)
            return .unowned("request destination changed")
        }
        // Checked while still uncommitted, so a handoff held past the ordinary lifetime is refused rather than
        // revived by the late-answer bound or a provider turn's bound (#430), which only a committed record gets.
        guard request.withAuthority({
            let record = {
                guard request.isCurrent(at: self.requestClock()) else { return false }
                request.committed = true
                self.replyRequests[context.id] = request
                if recordsInput { self.recordLastInput(to: context.binding.targetID, generation: generation) }
                return true
            }
            return peer.map { $0.performIfCurrent(record) == true } ?? record()
        }) == true else {
            dropUncommitted(context.id)
            return .unowned("reply authority changed")
        }
        evictedForHandoff[context.id] = nil // Committed: the eviction stands.
        if recordsInput { didNoteLastInput() }
        return .delivered(request: context.id)
    }

    /// Commit attribution under the retained gates; observers run after the gates release.
    private func recordLastInput(to target: String, generation: UUID) {
        let entry = LastInputLedger.Entry(connection: connectionID, generation: generation, at: requestClock())
        lastInputLedger?.record(entry, for: target)
    }

    private func didNoteLastInput() {
        replyEvent(WebSocketListenerEvent(event: "session_update_interaction", sessionID: connectionID))
    }

    private func send(
        _ input: borrowing AuthorizedInput, owner: HostReplyOwnership?, origin: DeliveryOrigin
    ) async throws -> SendOutcome {
        let (text, device) = (input.text, input.device)
        let expectedBinding = owner?.context.binding.sessionID ?? input.expectedBinding
        let policyGeneration = input.policyGeneration
        let finalAuthority = finalDeliveryAuthority(owner: owner, target: input.target)
        do {
            // A framed paste (#608) gets the paste line cap; every other gate is the same.
            return try await HailHost.$pastedIngress.withValue(input.carriesPaste) {
                // Keep the authorization generation and exact binding across host preflight suspensions (#1028).
                return try await TaskProgressWakeScope.$retained.withValue(finalAuthority) {
                    try await host.sendAuthorized(
                        text, policyGeneration: policyGeneration, from: device, expectedBinding: expectedBinding,
                        context: owner.flatMap { $0.contextual ? $0.context : nil },
                        confirmedHash: HeldSendScope.current.flatMap { $0.renewOnly ? nil : $0.entry.readBack.hash },
                        origin: origin
                    )
                }
            }
        } catch {
            if let owner { dropUncommitted(owner.context.id) }
            throw error
        }
    }

    /// Retain the reply permit, binding lease, peer and clock through every host suspension.
    /// HailHost supplies the single target-policy stage around these remaining stages.
    func finalDeliveryAuthority(
        owner: HostReplyOwnership?, target: String
    ) -> RetainedDeliveryStages {
        let peer = Self.deliveryPeer
        let request = owner.flatMap { replyRequests[$0.context.id] }
        let clock = requestClock, requiresOwner = owner != nil, createdAt = request?.createdAt
        let refuse = RetainedDeliveryStages.refusal(target: target)
        var retained = Self.ambientDeliveryStages ?? RetainedDeliveryStages()
        if let permit = request?.policyPermit {
            retained.gates[.replyPermit] = RetainedDeliveryStages.gate({ permit.performIfCurrent($0) == true },
                                                                      refusal: refuse)
        }
        if let lease = request?.bindingLease {
            retained.gates[.bindingLease] = RetainedDeliveryStages.gate({ lease.performIfCurrent($0) == true },
                                                                       refusal: refuse)
        }
        if let peer {
            retained.gates[.peerLifecycle] = RetainedDeliveryStages.gate({ peer.performIfCurrent($0) == true },
                                                                        refusal: refuse)
        }
        let current: @Sendable () throws -> Void = {
            guard let createdAt else {
                if requiresOwner { try refuse() }
                return
            }
            let elapsed = createdAt.duration(to: clock())
            guard elapsed >= .zero && elapsed < HostReplyRequest.lifetime else { return try refuse() }
        }
        retained.gates[.attemptCancellation] = DeliveryAdmission.Gate(validate: {
            try current()
        }, perform: { operation in
            try current()
            try operation()
        })
        return retained
    }

    /// Capability preflight does not grant execution. HailHost still checks shape, exact binding and policy.
    private func replyOwnership(
        for input: borrowing AuthorizedInput, generation: UUID
    ) async throws -> HostReplyOwnership? {
        let target = input.target
        let listing = try await host.registry.listing()
        guard let listed = listing.first(where: { $0.info.id == target }), let binding = listed.binding,
              listed.info.alive else { throw HostError.unknownTarget(target) }
        if let expected = input.expectedBinding, expected != binding { throw HostError.denied(.rebound(target)) }
        var context = ProviderTurnContext(
            utteranceID: input.utteranceID, connectionID: connectionID,
            binding: try .init(hostID: hostName, providerID: listed.info.kind, targetID: target, sessionID: binding)
        )
        let contextual: Bool
        do {
            // A contextual adapter always keeps its own fresh, out-of-band context id; a bound ambient reference is
            // never used for it, so the id cannot be one a model prompt carried.
            try await host.registry.requireInputDelivery(to: target, context: context, lineCount: 1)
            contextual = true
        } catch RegistryError.contextualDeliveryUnsupported {
            // Legacy generic input cannot establish a private reply recipient on its own. Only a reference the host
            // minted for this ambient handoff and wrote into its reply block (#230) is recorded, host-side, unleased.
            guard let reference = Self.ambientReplyReference else { return nil }
            context = ProviderTurnContext(id: reference, utteranceID: context.utteranceID,
                                          connectionID: context.connectionID, binding: context.binding)
            contextual = false
        }
        // Listings are snapshots, not leases. Contextual adapters without cooperative binding authority
        // refuse before dispatch; they must not masquerade as safe private reply bridges.
        let lease = contextual ? try await host.registry.acquireReplyBindingLease(context.binding) : nil
        guard let permit = await host.replyPublicationPermit(for: context.binding) else {
            throw HostError.denied(.notAllowed(target))
        }
        try recordOwner(context, generation: generation, permit: permit, lease: lease)
        return HostReplyOwnership(context: context, contextual: contextual)
    }

    /// The record is minted only while the captured selection still holds, under capacity, never over another.
    private func recordOwner(
        _ context: ProviderTurnContext, generation: UUID, permit: ReplyPublicationPermit,
        lease: ProviderReplyBindingLease?
    ) throws {
        let target = context.binding.targetID
        pruneReplyRequests()
        guard case .ready = state, generation == selectionGeneration, covers(target) else {
            throw HostError.denied(.notAllowed(target))
        }
        // A duplicate is refused below, so it must not first evict another request's late record (#430).
        if replyRequests.count >= HostReplyRequest.capacity, replyRequests[context.id] == nil {
            evictOldestLateRequest(admitting: context.id)
        }
        guard replyRequests.count < HostReplyRequest.capacity else { throw ProviderContractError.capacityExceeded }
        guard replyRequests[context.id] == nil else { throw HostError.denied(.notAllowed(target)) }
        var request = HostReplyRequest(
            context: context, generation: generation, createdAt: requestClock(),
            policyPermit: permit, bindingLease: lease
        )
        request.awaitsTurnEnd = providerTurnEndsReported
        replyRequests[context.id] = request
    }

    private func route(_ control: ControlPayload, version: Int) async -> HostSessionResult {
        switch control {
        case .ping(let nonce):
            return HostSessionResult(frames: [response(.pong(nonce: nonce), version: version)])
        case .listTargets:
            return await listTargets(version: version)
        case .select(let targetID):
            return await select(targetID, version: version)
        case .escape(let targetID):
            return await escape(targetID, version: version)
        case .overheardScope(let scope):
            // Already a closed-vocabulary value (the decoder refuses anything else); nothing is sent back.
            overheardScope = scope
            return HostSessionResult(frames: [])
        case .hello:
            return failure(.malformed, "hello already received", close: true, version: version)
        default:
            return failure(.unauthorized, "connection probe is read-only", close: false, version: version)
        }
    }

    private func listTargets(version: Int) async -> HostSessionResult {
        do {
            return HostSessionResult(frames: [response(.targets(named(try await policyFilteredTargets())),
                                                       version: version)])
        } catch {
            return failure(.malformed, "target listing unavailable", close: false, version: version)
        }
    }

    private func select(_ targetID: String, version: Int) async -> HostSessionResult {
        do {
            guard try await policyFilteredTargets().contains(where: { $0.id == targetID && $0.alive }) else {
                return failure(.notAllowed, "target is unavailable or not allowed", close: false, version: version)
            }
            if selectedTarget != targetID {
                let nextGeneration = UUID()
                selectionWillChange?(connectionID, queuedAudioStopTargets() ?? [], targetID, nextGeneration)
                selectionGeneration = nextGeneration
                host.heldRequests.select(selectionGeneration, connection: connectionID)
                replyRequests.removeAll()
                evictedForHandoff.removeAll() // The old selection's evictions can never be restored (#723).
                selectedTarget = targetID
            }
            return HostSessionResult(frames: [])
        } catch {
            return failure(.malformed, "target selection unavailable", close: false, version: version)
        }
    }

    private func escape(_ targetID: String, version: Int) async -> HostSessionResult {
        guard targetID == selectedTarget else {
            return failure(.notAllowed, "select the destination before sending Escape", close: false, version: version)
        }
        do {
            try await host.escape(targetID)
            return HostSessionResult(frames: [])
        } catch {
            return deliveryFailure(error, version: version)
        }
    }

    private func deliveryFailure(_ error: any Error, version: Int) -> HostSessionResult {
        failure(deliveryCode(error), "target action was refused", close: false, version: version)
    }

    /// The code a refused request is answered with (#608): `paste_refused` in place of `not_allowed` or `malformed` for
    /// a request that carried a paste, from a device that takes request refusals. Every other code, lockdown and
    /// rate limits included, and every other request, keeps its own.
    static func refusalCode(_ code: ErrorCode, carriesPaste: Bool, takesRequestRefusals: Bool) -> ErrorCode {
        carriesPaste && takesRequestRefusals && (code == .notAllowed || code == .malformed) ? .pasteRefused : code
    }

    /// `paste_refused` for a device that advertised `request_refusals`; `code` otherwise, as before (#608).
    private func pasteRefusal(_ code: ErrorCode) -> ErrorCode {
        peerCapabilities.contains(RequestRefusals.capability) ? .pasteRefused : code
    }

    private func deliveryCode(_ error: any Error) -> ErrorCode {
        switch error {
        case HostError.unknownTarget: .unknownTarget
        case HostError.denied(.lockdown): .lockdown
        case ProviderContractError.capacityExceeded: .rateLimited
        case is HostError, is AdapterError, is RegistryError: .notAllowed
        default: .malformed
        }
    }

    /// The owner's voice routes (#636) over the policy-filtered listing: a listed route shows its name, and a route
    /// that is not listed, allowed and bound shows as offline (`alive: false`) so the device can say so rather than
    /// hide it. Names change only what is shown. Ids, policy and selection are untouched, and `select` reads the
    /// unnamed listing, so an offline route cannot be selected.
    private func named(_ targets: [TargetInfo]) -> [TargetInfo] {
        #if os(macOS)
        guard let routes = authorizer.voiceRoutes else { return targets }
        var named = targets.map { target in
            var target = target
            if let route = routes.route(for: target.id) { target.name = route.name }
            return target
        }
        for route in routes.routes where !targets.contains(where: { $0.id == route.target }) {
            let kind = route.target.prefix { $0 != ":" }
            named.append(TargetInfo(id: route.target, kind: String(kind), name: route.name, alive: false))
        }
        return named.sorted { $0.id < $1.id }
        #else
        return targets
        #endif
    }

    func policyFilteredTargets() async throws -> [TargetInfo] {
        let listing = try await host.registry.listing()
        guard let policy = await host.refreshedPolicy() else { return [] }
        return listing.compactMap { listed in
            guard let allowed = policy.targets[listed.info.id], allowed.binding == listed.binding else { return nil }
            return listed.info
        }
    }
}

// Queue authority lives on the request owner; local socket ticket checks never mint or restore a request.
extension HostSession {
    /// Matches the CLI's 35-minute watchdog plus its maximum ten-minute rate-limit extension.
    static let replyQueueLifetime: Duration = .seconds(45 * 60)

    func trackQueuedReplyAuthority() {
        queuedReplyDeadlines = queuedReplyDeadlines.filter { id, _ in
            replyRequests[id].map(Self.awaitingReplyAudio) == true
        }
        for (id, request) in replyRequests where Self.awaitingReplyAudio(request) && queuedReplyDeadlines[id] == nil {
            guard let textAt = request.firstFrameAt else { continue }
            queuedReplyDeadlines[id] = textAt.advanced(by: Self.replyQueueLifetime)
        }
        guard !queuedReplyDeadlines.isEmpty else {
            queuedReplyAuthorityTask?.cancel()
            queuedReplyAuthorityTask = nil
            return
        }
        guard queuedReplyAuthorityTask == nil else { return }
        queuedReplyAuthorityTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard await self?.renewQueuedReplyAuthority() == true else { return }
            }
        }
    }

    private static func awaitingReplyAudio(_ request: HostReplyRequest) -> Bool {
        request.queuedAudioAuthority != nil && request.committed && request.textDelivered
            && request.descriptor?.audioStreamID != nil
            && request.audioSequence == 0 && !request.audioFinished
    }

    /// Only existing, still-current records renew. Privacy/selection drops and revoked permits are irreversible.
    /// No frame, sequence, descriptor, pin or in-flight state is fabricated by this reservation heartbeat.
    @discardableResult func renewQueuedReplyAuthority() -> Bool {
        let now = requestClock()
        for (id, deadline) in queuedReplyDeadlines {
            guard var request = replyRequests[id], Self.awaitingReplyAudio(request) else { continue }
            if now >= deadline {
                replyRequests[id] = nil
                replyEvent(WebSocketListenerEvent(event: "reply_queue_authority",
                    detail: "reason=queue_timeout request=\(id.uuidString)"))
                continue
            }
            guard ReplyConnectionStopGate.permits(request),
                  request.queuedAudioAuthority?.isCurrent() != false, request.isCurrent(at: now),
                  request.generation == selectionGeneration,
                  request.descriptor.map({ !stoppedReplies.contains($0.id) }) == true else {
                replyRequests[id] = nil
                continue
            }
            let renewed = request.withAuthority {
                let heartbeat = requestClock()
                guard heartbeat < deadline, ReplyConnectionStopGate.permits(request),
                      request.queuedAudioAuthority?.isCurrent() != false,
                      request.isCurrent(at: heartbeat) else { return false }
                // Before first audio these are reservation heartbeats. The stream receives its full watchdog
                // after the last heartbeat, with the same five-minute rendering margin as a new CLI stream.
                request.firstFrameAt = heartbeat
                request.lastFrameAt = heartbeat
                if request.providerTurnEndedAt != nil { request.providerTurnEndedAt = heartbeat }
                replyRequests[id] = request
                return true
            }
            if renewed != true { replyRequests[id] = nil }
        }
        guard !queuedReplyDeadlines.isEmpty else {
            queuedReplyAuthorityTask = nil
            return false
        }
        return true
    }
}
