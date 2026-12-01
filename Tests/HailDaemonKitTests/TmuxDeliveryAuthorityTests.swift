import HailProtocol
import Synchronization
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1))) struct TmuxDeliveryAuthorityTests {
    @Test func retirementDuringBufferFillPastesNothing() async throws {
        let rig = try await TmuxAuthorityRig.make(.fill)
        defer { rig.runner.gate.fire() }
        let sending = Task { try await rig.send() }
        try await rig.runner.gate.waitUntilSuspended()
        try await rig.retire()
        await #expect(throws: HostError.denied(.notAllowed(TmuxAuthorityRig.target))) {
            try await rig.runner.gate.finish(sending)
        }
        #expect(rig.runner.pasted.isEmpty)
        #expect(rig.runner.enters == 0)
        #expect(rig.runner.calls.filter { $0.contains("set-buffer") }.count == 1)
        #expect(rig.runner.calls.last?.contains("delete-buffer") == true)
    }

    @Test func retirementAfterPasteCompletesTheSubmission() async throws {
        let rig = try await TmuxAuthorityRig.make(.paste, input: "owner draft ")
        defer { rig.runner.gate.fire() }
        let sending = Task { try await rig.send() }
        try await rig.runner.gate.waitUntilSuspended()
        try await rig.retire()
        try await rig.runner.gate.finish(sending)
        #expect(rig.runner.pasted == ["synthetic input"])
        #expect(rig.runner.enters == 1)
        let enter: [String] = ["send-keys", "-t", "%2", "Enter"]
        #expect(rig.runner.calls.filter { $0.contains("send-keys") } == [enter])
        #expect(rig.runner.input.isEmpty)
        #expect(!rig.log.all.contains { $0.event == "tmux_policy_retired_unsent" })
        try await rig.adapter.deliver("later input", to: "codex", binding: TmuxAuthorityRig.binding)
        #expect(rig.runner.enters == 2)
        #expect(rig.runner.pasted == ["synthetic input", "later input"])
        #expect(rig.runner.calls.filter { $0.contains("send-keys") } == [enter, enter])
        #expect(rig.runner.input.isEmpty)
        #expect(!rig.log.all.contains { $0.event == "tmux_input_pending" })
    }

    // #1544: explicitly framed input still refuses Enter when the pane changes to a shell.
    @Test(arguments: [false, true])
    func retirementDuringDefinitiveEnterRefusalTracksPriorEnter(retry: Bool) async throws {
        let rig = try await TmuxAuthorityRig.make(.enterRefusal)
        if retry { rig.runner.requireRetry() }
        defer { rig.runner.gate.fire() }
        let text = try PastedContent.frame(spoken: "synthetic input", pasted: "synthetic data")
        let authority = rig.deliveryAuthority(classification: .framedPaste)
        let sending = Task {
            let adapter: any Adapter = rig.adapter
            try await adapter.deliver(text, to: "codex", binding: TmuxAuthorityRig.binding, authority: authority)
        }
        try await rig.runner.gate.waitUntilSuspended()
        try await rig.retire()
        await #expect {
            try await rig.runner.gate.finish(sending)
        } throws: { error in
            if retry { return (error as? PolicyRetiredDelivery) == .possiblySubmitted }
            return (error as? AdapterError) == .deliveryFailed(PastedContent.agentOnlyRefusal)
        }
        #expect(rig.runner.pasted == [text])
        #expect(rig.runner.input == text + (retry ? "\n  " : ""))
        #expect(rig.runner.enters == (retry ? 1 : 0))
        await #expect {
            let adapter: any Adapter = rig.adapter
            try await adapter.deliver(
                "later input", to: "codex", binding: TmuxAuthorityRig.binding,
                authority: rig.host.targetPolicy.snapshot(for: TmuxAuthorityRig.target).deliveryAuthority
            )
        } throws: { error in
            (error as? AdapterError) == .inputPending(reason: .tainted)
        }
        #expect(rig.runner.pasted == [text])
        #expect(rig.runner.enters == (retry ? 1 : 0))
        #expect(!rig.log.all.contains { $0.event == "tmux_policy_retired_unsent" })
    }

    @Test func retirementAfterPasteNeverClearsAReboundPane() async throws {
        let rig = try await TmuxAuthorityRig.make(.paste)
        defer { rig.runner.gate.fire() }
        let sending = Task { try await rig.send() }
        try await rig.runner.gate.waitUntilSuspended()
        try await rig.retire()
        rig.runner.rebind()
        await #expect(throws: AdapterError.rebound("codex")) {
            try await rig.runner.gate.finish(sending)
        }
        #expect(rig.runner.enters == 0)
        #expect(!rig.runner.calls.contains { $0.contains("send-keys") })
    }

    @Test func retirementWhileQueuedBehindAnotherPanePastesNothing() async throws {
        let rig = try await TmuxAuthorityRig.make(.paste)
        defer { rig.runner.gate.fire() }
        let first = Task { try await rig.adapter.deliver("first", to: "claude-hail", binding: nil) }
        try await rig.runner.gate.waitUntilSuspended()
        let checked = Mutex(false)
        let authority = DeliveryAuthority {
            checked.withLock { $0 = true }
            try rig.authority.requireCurrent()
        }
        let second = Task {
            let adapter: any Adapter = rig.adapter
            try await adapter.deliver("synthetic input", to: "codex", binding: TmuxAuthorityRig.binding,
                                      authority: authority)
        }
        try await selectionPreflightStep("queued delivery admission") {
            while !checked.withLock({ $0 }) { try Task.checkCancellation(); await Task.yield() }
        }
        try await rig.retire()
        try await rig.runner.gate.finish(first)
        await #expect(throws: HostError.denied(.notAllowed(TmuxAuthorityRig.target))) {
            try await selectionPreflightStep("queued delivery refusal") { try await second.value }
        }
        #expect(rig.runner.pasted == ["first"])
        #expect(rig.runner.enters == 1)
    }

    @Test func currentAuthorityKeepsTheMainPasteAndEnterSequence() async throws {
        let rig = try await TmuxAuthorityRig.make()
        try await rig.send()
        #expect(rig.runner.pasted == ["synthetic input"])
        #expect(rig.runner.enters == 1)
        let guarded = rig.runner.calls
        let plain = try await TmuxAuthorityRig.make()
        try await plain.adapter.deliver("synthetic input", to: "codex", binding: TmuxAuthorityRig.binding)
        // UUID buffer names vary; every command and its other arguments must remain the same.
        func normalized(_ calls: [[String]]) -> [[String]] {
            calls.map { $0.map { $0.hasPrefix("hail-") ? "hail-buffer" : $0 } }
        }
        #expect(normalized(guarded) == normalized(plain.runner.calls))
    }
}
