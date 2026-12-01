import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit

@Suite struct HerdrAdapterTests {
    private static let pane = "w1:p2"
    private static let binding = "term_1|arbitrary-agent-kind"
    private static let agent = """
        {"pane_id":"w1:p2","terminal_id":"term_1","agent":"arbitrary-agent-kind","agent_status":"idle"}
        """

    @Test func herdrOrdinaryDeliveryRequiresOperationBearingAdmission() async throws {
        let fake = FakeHerdrTransport()
        let adapter = HerdrAdapter(transport: fake)
        let registry = Registry()
        try await registry.register(adapter)
        let refusal = AdapterError.deliveryFailed("operation_bearing_admission_required")
        await #expect(throws: refusal) {
            try await registry.deliver("synthetic prompt", to: "herdr:w1:p2", binding: Self.binding)
        }
        await #expect(throws: refusal) {
            try await adapter.deliver("synthetic prompt", to: Self.pane, binding: Self.binding,
                                      authority: DeliveryAuthority(check: {}))
        }
        #expect(fake.trace.isEmpty)
    }

    @Test func herdrAdmittedPromptRequiresExpectedBinding() async throws {
        let fake = FakeHerdrTransport()
        let adapter = HerdrAdapter(transport: fake)
        await #expect(throws: AdapterError.deliveryFailed("expected_binding_required")) {
            try await adapter.deliver("synthetic prompt", to: Self.pane, binding: nil, authority: fake.authority())
        }
        #expect(fake.trace.isEmpty)
    }

    @Test func herdrVerifiesBindingBeforeAdmission() async throws {
        let fake = FakeHerdrTransport()
        let adapter = HerdrAdapter(transport: fake)
        let authority = fake.authority()
        await #expect(throws: AdapterError.rebound(Self.pane)) {
            try await adapter.deliver("synthetic prompt", to: Self.pane, binding: "old", authority: authority)
        }
        #expect(fake.trace == ["agent.get"])

        try await adapter.deliver("synthetic prompt", to: Self.pane, binding: Self.binding, authority: authority)
        #expect(fake.trace == ["agent.get", "agent.get", "admit", "agent.prompt", "agent.get"])
        #expect(fake.requests.first { $0.method == .prompt }?.params ==
                .init(target: Self.pane, text: "synthetic prompt"))
        #expect(fake.endpoints == [FakeHerdrTransport.endpoint, FakeHerdrTransport.endpoint])
        let mutationDeadlines = fake.deadlines.dropFirst()
        let deadline = try #require(mutationDeadlines.first)
        #expect(mutationDeadlines.count == 3)
        #expect(mutationDeadlines.allSatisfy { $0 == deadline })
    }

    @Test(arguments: [false, true])
    func herdrPostPromptRebindingFailsWithoutRetry(_ changedInPromptReply: Bool) async throws {
        let prompted = Mutex(false)
        let fake = FakeHerdrTransport(reply: { request in
            if request.method == .prompt { prompted.withLock { $0 = true } }
            let reply = Self.reply(to: request)
            if changedInPromptReply, request.method == .prompt {
                return reply.replacingOccurrences(of: "arbitrary-agent-kind", with: "replacement")
            }
            if !changedInPromptReply, request.method == .get, prompted.withLock({ $0 }) {
                return reply.replacingOccurrences(of: "term_1", with: "term_2")
            }
            return reply
        })
        let adapter = HerdrAdapter(transport: fake)
        await #expect(throws: AdapterError.deliveryFailed("delivery_integrity_failed")) {
            try await adapter.deliver("synthetic prompt", to: Self.pane, binding: Self.binding,
                                      authority: fake.authority())
        }
        #expect(fake.trace == ["agent.get", "admit", "agent.prompt", "agent.get"])
    }

    @Test func herdrRetiredAdmissionSendsNoPrompt() async throws {
        let fake = FakeHerdrTransport()
        let adapter = HerdrAdapter(transport: fake)
        await #expect(throws: DeliveryAdmissionError.invalidGate) {
            try await adapter.deliver("synthetic prompt", to: Self.pane, binding: Self.binding,
                                      authority: fake.authority(retired: true))
        }
        #expect(fake.trace == ["agent.get", "admit"])
    }

    @Test func herdrSocketReplacementPreventsAdmission() async throws {
        let fake = FakeHerdrTransport(replaceAfterGet: true)
        let adapter = HerdrAdapter(transport: fake)
        await #expect(throws: AdapterError.deliveryFailed("socket_changed")) {
            try await adapter.deliver("synthetic prompt", to: Self.pane, binding: Self.binding,
                                      authority: fake.authority())
        }
        #expect(fake.trace == ["agent.get"])
    }

    @Test(arguments: [false, true])
    func herdrBlockedDialogHasNoEffects(_ blockedBeforePrompt: Bool) async throws {
        let fake = FakeHerdrTransport(reply: { request in
            if blockedBeforePrompt {
                let agent = Self.agent.replacingOccurrences(of: "idle", with: "blocked")
                return #""result":{"type":"agent_info","agent":\#(agent)}"#
            }
            if request.method == .prompt {
                return #""error":{"code":"agent_blocked","message":"synthetic dialog content"}"#
            }
            return Self.reply(to: request)
        })
        let adapter = HerdrAdapter(transport: fake)
        let block = DialogBlock(cause: .known(.toolPermission), effects: .none)
        await #expect(throws: AdapterError.blockedByDialog(block)) {
            try await adapter.deliver("synthetic prompt", to: Self.pane, binding: Self.binding,
                                      authority: fake.authority())
        }
        let expected = blockedBeforePrompt ? ["agent.get"] : ["agent.get", "admit", "agent.prompt", "agent.get"]
        #expect(fake.trace == expected)
    }

    @Test func herdrEscapeSendsLogicalEsc() async throws {
        let fake = FakeHerdrTransport()
        let adapter = HerdrAdapter(transport: fake)
        try await adapter.escape(Self.pane, binding: Self.binding)
        #expect(fake.trace == ["agent.get", "agent.send_keys"])
        #expect(fake.requests.last?.params == .init(target: Self.pane, keys: ["esc"]))
        #expect(fake.endpoints.last == FakeHerdrTransport.endpoint)
    }
}

extension HerdrAdapterTests {
    @Test func herdrCaptureFallsBackToVisible() async throws {
        let fake = FakeHerdrTransport(reply: { request in
            if request.params.source == .recentUnwrapped {
                return #""error":{"code":"agent_not_idle","message":"synthetic refusal"}"#
            }
            return Self.reply(to: request)
        })
        let adapter = HerdrAdapter(transport: fake)
        #expect(try await adapter.capture(Self.pane) == "synthetic output")
        #expect(fake.trace == ["agent.read", "agent.read"])
        #expect(fake.requests.map(\.params) == [
            .init(target: Self.pane, source: .recentUnwrapped),
            .init(target: Self.pane, source: .visible)
        ])
        #expect(fake.endpoints.last == FakeHerdrTransport.endpoint)
    }

    @Test func herdrSupportsAnArbitraryAgentName() async throws {
        let fake = FakeHerdrTransport()
        let adapter = HerdrAdapter(transport: fake)
        let registry = Registry()
        try await registry.register(adapter)
        let target = try #require(try await registry.listing().first)
        #expect(target.info.id == "herdr:w1:p2")
        #expect(target.binding == Self.binding)
        try await registry.deliver("synthetic prompt", to: target.info.id, binding: target.binding,
                                   authority: fake.authority())
        #expect(fake.trace == ["agent.list", "agent.get", "admit", "agent.prompt", "agent.get"])
    }

    @Test func herdrLogsOnlyEventAndReasonTokens() async throws {
        let fake = FakeHerdrTransport(reply: { request in
            if request.method == .prompt || request.method == .read || request.method == .list {
                return #""error":{"code":"synthetic-private-code","message":"synthetic private prompt/output/path"}"#
            }
            return Self.reply(to: request)
        })
        let log = Mutex<[String]>([])
        let adapter = HerdrAdapter(transport: fake) { event, reason in
            log.withLock { $0.append("\(event) \(reason)") }
        }
        let registry = Registry()
        try await registry.register(adapter)
        #expect(try await registry.listing().isEmpty)
        #expect(await registry.lastFailures == ["herdr": "remote_refused"])
        await #expect(throws: AdapterError.deliveryFailed("remote_refused")) {
            try await adapter.deliver("synthetic private prompt", to: Self.pane, binding: Self.binding,
                                      authority: fake.authority())
        }
        await #expect(throws: AdapterError.captureFailed("remote_refused")) {
            _ = try await adapter.capture(Self.pane)
        }
        #expect(log.withLock { $0 } == [
            "agent.list remote_refused", "agent.prompt remote_refused", "agent.read remote_refused"
        ])
    }

    static func reply(to request: HerdrRequest) -> String {
        switch request.method {
        case .list: #""result":{"type":"agent_list","agents":[\#(agent)]}"#
        case .get: #""result":{"type":"agent_info","agent":\#(agent)}"#
        case .prompt: #""result":{"type":"agent_prompted","agent":\#(agent)}"#
        case .sendKeys: #""result":{"type":"ok"}"#
        case .read: #""result":{"type":"pane_read","read":{"pane_id":"w1:p2","text":" synthetic output\n"}}"#
        }
    }
}
