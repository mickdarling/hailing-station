import Foundation

actor HerdrAdapter: LaunchAdmittingDelivery {
    private static let admissionRequired = AdapterError.deliveryFailed("operation_bearing_admission_required")
    static let adapterKind = "herdr"
    nonisolated let kind = HerdrAdapter.adapterKind
    private let transport: any HerdrTransport
    private let log: @Sendable (String, String) -> Void
    private var mutations: [(id: UUID, ready: AsyncStream<Void>.Continuation)] = []

    init(transport: any HerdrTransport, log: @escaping @Sendable (String, String) -> Void = { _, _ in }) {
        self.transport = transport
        self.log = log
    }

    func listTargets() async throws -> [AdapterTarget] {
        do {
            let (result, _) = try await call(HerdrRequest(method: .list))
            guard let agents = result.agents else { throw HerdrFailure.malformedLine }
            var names = Set<String>()
            return try agents.compactMap { agent in
                guard let binding = agent.binding else { return nil }
                guard !agent.paneID.isEmpty, names.insert(agent.paneID).inserted else {
                    throw HerdrFailure.malformedLine
                }
                return AdapterTarget(name: agent.paneID, binding: binding)
            }
        } catch let failure as HerdrFailure {
            log("agent.list", failure.rawValue)
            throw failure
        }
    }

    func deliver(_ text: String, to target: String, binding: String?) async throws {
        throw Self.admissionRequired
    }

    func deliver(_ text: String, to target: String, binding: String?, authority: DeliveryAuthority) async throws {
        guard authority.supportsAdmission else { throw Self.admissionRequired }
        guard let binding else { throw AdapterError.deliveryFailed("expected_binding_required") }
        guard !text.contains(where: \.isNewline), text.contains(where: { !$0.isWhitespace }) else {
            log("agent.prompt", "invalid_prompt")
            throw AdapterError.deliveryFailed("invalid_prompt")
        }
        try await mutate(HerdrRequest(method: .prompt, params: .init(target: target, text: text)),
                         target: target, binding: binding, authority: authority)
    }

    func escape(_ target: String, binding: String?) async throws {
        try await mutate(HerdrRequest(method: .sendKeys, params: .init(target: target, keys: ["esc"])),
                         target: target, binding: binding, authority: nil)
    }

    func capture(_ target: String) async throws -> String {
        do {
            let request = HerdrRequest(method: .read, params: .init(target: target, source: .recentUnwrapped))
            let reply = try await transport.exchange(request, matching: nil, deadline: newDeadline(), launch: nil)
            do {
                return try capturedText(request.decode(reply.line), pane: target)
            } catch HerdrFailure.agentNotIdle {
                let fallback = HerdrRequest(method: .read, params: .init(target: target, source: .visible))
                let (result, _) = try await call(fallback, matching: reply.endpoint)
                return try capturedText(result, pane: target)
            }
        } catch let failure as HerdrFailure {
            log("agent.read", failure.rawValue)
            throw AdapterError.captureFailed(failure.rawValue)
        }
    }
}

extension HerdrAdapter {
    /// Keep two prompt/key sequences from interleaving while either is awaiting the server.
    private func mutate(
        _ request: HerdrRequest, target: String, binding: String?, authority: DeliveryAuthority?
    ) async throws {
        guard request.method != .prompt || authority != nil else { throw Self.admissionRequired }
        let deadline = newDeadline()
        let id = UUID()
        let (turn, ready) = AsyncStream<Void>.makeStream()
        if mutations.isEmpty { ready.finish() }
        mutations.append((id, ready))
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            ready.finish()
        }
        defer {
            timeout.cancel()
            finishMutation(id)
        }
        do {
            // Readiness, expiry and cancellation all wake the waiter. Only readiness can launch.
            var iterator = turn.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
            guard ContinuousClock().now < deadline else { throw HerdrFailure.timedOut }
            timeout.cancel()
            try await runMutation(request, target: target, binding: binding, authority: authority, deadline: deadline)
        } catch let failure as HerdrFailure {
            log(request.method.rawValue, failure.rawValue)
            throw Self.mutationError(failure, target: target)
        }
    }

    private func finishMutation(_ id: UUID) {
        guard let index = mutations.firstIndex(where: { $0.id == id }) else { return }
        mutations.remove(at: index)
        if index == 0 { mutations.first?.ready.finish() }
    }

    private func runMutation(
        _ request: HerdrRequest, target: String, binding: String?, authority: DeliveryAuthority?,
        deadline: ContinuousClock.Instant
    ) async throws {
        let cancellation = DeliveryAbandonment()
        let launch = CommandLaunch { operation in
            if let authority {
                try authority.admit { try cancellation.perform(operation) }
            } else {
                try cancellation.perform(operation)
            }
        }
        // Once launched, finish observing the attempt even if its caller abandons it.
        try await withTaskCancellationHandler {
            let job = Task {
                try cancellation.check()
                try await performMutation(request, target: target, binding: binding, launch: launch, deadline: deadline)
            }
            try await job.value
        } onCancel: {
            cancellation.abandon()
        }
    }

    private func performMutation(
        _ request: HerdrRequest, target: String, binding: String?, launch: CommandLaunch,
        deadline: ContinuousClock.Instant
    ) async throws {
        let verify = HerdrRequest(method: .get, params: .init(target: target))
        let (result, endpoint) = try await call(verify, deadline: deadline)
        let agent = try HerdrAgent.verified(result.agent, target: target, binding: binding)
        if request.method == .prompt {
            if agent.status == "blocked" { throw HerdrFailure.agentBlocked }
            try await prompt(request, recipient: agent, endpoint: endpoint, launch: launch, deadline: deadline)
        } else {
            _ = try await call(request, matching: endpoint, launch: launch, deadline: deadline)
        }
    }

    /// Like tmux, this trusts the local UID. For pane-addressed agent.prompt, we reverify the binding
    /// before and after delivery. Atomic expected_terminal_id/expected_agent pinning is an upstream ask.
    private func prompt(
        _ request: HerdrRequest, recipient: HerdrAgent, endpoint: HerdrSocketIdentity, launch: CommandLaunch,
        deadline: ContinuousClock.Instant
    ) async throws {
        let outcome: Result<HerdrResult, any Error>
        do {
            outcome = .success(try await call(request, matching: endpoint, launch: launch, deadline: deadline).0)
        } catch { outcome = .failure(error) }
        if launch.evidence == .possiblyExecuted {
            do {
                let verify = HerdrRequest(method: .get, params: .init(target: recipient.paneID))
                let (after, _) = try await call(verify, matching: endpoint, deadline: deadline)
                _ = try HerdrAgent.verified(after.agent, target: recipient.paneID, binding: recipient.binding)
                if case .success(let result) = outcome {
                    _ = try HerdrAgent.verified(result.agent, target: recipient.paneID, binding: recipient.binding)
                }
            } catch {
                if case .failure(let failure) = outcome, failure as? HerdrFailure == .agentBlocked { throw failure }
                throw HerdrFailure.deliveryIntegrityFailed
            }
        }
        _ = try outcome.get()
    }

    private func newDeadline() -> ContinuousClock.Instant { ContinuousClock().now + transport.timeout }

    private func capturedText(_ result: HerdrResult, pane: String) throws -> String {
        guard let read = result.read, read.paneID == pane else { throw HerdrFailure.malformedLine }
        return read.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func call(
        _ request: HerdrRequest, matching endpoint: HerdrSocketIdentity? = nil, launch: CommandLaunch? = nil,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> (HerdrResult, HerdrSocketIdentity) {
        let reply = try await transport.exchange(request, matching: endpoint, deadline: deadline ?? newDeadline(),
                                                 launch: launch)
        return (try request.decode(reply.line), reply.endpoint)
    }

    private static func mutationError(_ failure: HerdrFailure, target: String) -> AdapterError {
        switch failure {
        case .agentBlocked: .blockedByDialog(DialogBlock(cause: .known(.toolPermission), effects: .none))
        case .agentNotFound: .unknownTarget(target)
        case .bindingChanged: .rebound(target)
        default: .deliveryFailed(failure.rawValue)
        }
    }
}
