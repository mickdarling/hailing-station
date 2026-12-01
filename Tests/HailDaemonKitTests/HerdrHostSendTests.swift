import Synchronization
import Testing
@testable import HailDaemonKit

@Suite(.frozenGuardBudget) struct HerdrHostSendTests {
    private static let target = "herdr:w1:p2"
    private static let binding = "term_1|arbitrary-agent-kind"
    private static let text = "synthetic prompt"

    @Test(arguments: [false, true])
    func hostSendAdmitsHerdrPrompt(_ retainedGeneration: Bool) async throws {
        let transport = FakeHerdrTransport()
        let host = try await host(transport, store: InMemoryPolicyStore(try allowedPolicy()))

        let outcome: SendOutcome
        if retainedGeneration {
            let generation = await host.inputPolicyGeneration(for: Self.target)
            outcome = try await host.sendAuthorized(Self.text, policyGeneration: generation, from: "synthetic-voice",
                                                    expectedBinding: Self.binding, context: nil)
        } else {
            outcome = try await host.send(Self.text, to: Self.target)
        }
        #expect(outcome == .delivered([Self.text]))
        #expect(transport.trace == ["agent.list", "agent.get", "agent.prompt", "agent.get"])
        #expect(transport.requests.first { $0.method == .prompt }?.params ==
                .init(target: "w1:p2", text: Self.text))
    }

    @Test func ordinaryHostSendRefusesPolicyRetiredDuringHerdrPreflight() async throws {
        let store = InMemoryPolicyStore(try allowedPolicy())
        let transport = FakeHerdrTransport(beforeReply: { request in
            if request.method == .get { store.overwrite(Policy()) }
        })
        let host = try await host(transport, store: store)

        await #expect(throws: HostError.denied(.notAllowed(Self.target))) {
            try await host.send(Self.text, to: Self.target)
        }
        #expect(transport.trace == ["agent.list", "agent.get"])
    }

    @Test(arguments: [HerdrFailure.socketUnavailable, .timedOut])
    func herdrBlockedReplySurvivesFailedPostflight(_ failure: HerdrFailure) async throws {
        let prompted = Mutex(false)
        let transport = FakeHerdrTransport(beforeReply: { request in
            if request.method == .get, prompted.withLock({ $0 }) { throw failure }
        }, reply: { request in
            if request.method == .prompt {
                prompted.withLock { $0 = true }
                return #""error":{"code":"agent_blocked","message":"synthetic dialog content"}"#
            }
            return HerdrAdapterTests.reply(to: request)
        })
        let host = try await host(transport, store: InMemoryPolicyStore(try allowedPolicy()))
        let block = DialogBlock(cause: .known(.toolPermission), effects: .none)
        await #expect(throws: AdapterError.blockedByDialog(block)) {
            try await host.send(Self.text, to: Self.target)
        }
        #expect(transport.trace == ["agent.list", "agent.get", "agent.prompt", "agent.get"])
    }

    @Test func ordinaryTmuxSendStillUsesLegacyDeliveryWithHerdrRegistered() async throws {
        let registry = Registry()
        let transport = FakeHerdrTransport()
        let runner = LegacyTmuxRunner()
        try await registry.register(HerdrAdapter(transport: transport))
        try await registry.register(TmuxAdapter(runner: runner, pollInterval: nil))
        let host = try HailHost(registry: registry, store: InMemoryPolicyStore())
        let target = "tmux:codex"
        _ = try await host.allow(target, tier: .open)

        #expect(try await host.send(Self.text, to: target) == .delivered([Self.text]))
        #expect(await runner.commands.delivered == [Self.text, "Enter"])
        #expect(transport.trace == ["agent.list", "agent.list"])
    }

    private func allowedPolicy() throws -> Policy {
        var policy = Policy()
        try policy.allow(Self.target, binding: Self.binding, tier: .open)
        return policy
    }

    private func host(_ transport: FakeHerdrTransport, store: InMemoryPolicyStore) async throws -> HailHost {
        let registry = Registry()
        try await registry.register(HerdrAdapter(transport: transport))
        return try HailHost(registry: registry, store: store)
    }
}

/// A guarded tmux handoff would refuse this runner, which has only the ordinary command entry point.
private struct LegacyTmuxRunner: CommandRunner {
    let commands = FakeCommandRunner.serving(SessionListing(twoSessions))

    func run(_ executable: String, _ arguments: [String]) async throws -> CommandResult {
        try await commands.run(executable, arguments)
    }
}
