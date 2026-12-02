import HailProtocol
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget) struct TmuxCurrentAuthorityTests {
    private static let timing = TmuxSubmitTiming(
        settleFloor: .milliseconds(1), pollInterval: .milliseconds(1), quiet: .milliseconds(2),
        settleLimit: .milliseconds(10), confirmLimit: .milliseconds(10), clearLimit: .milliseconds(10)
    )

    @Test func currentAuthorityConfirmsAndRetriesSubmit() async throws {
        let rig = try await TmuxAuthorityRig.make()
        for retry in [false, true] {
            let pane = ScriptedPane(afterEnter: retry
                ? [ScriptedPane.absorbedScreen, ScriptedPane.submittedScreen] : [ScriptedPane.submittedScreen])
            let harness = SubmitHarness(pane, timing: Self.timing)
            let adapter: any Adapter = harness.adapter
            try await adapter.deliver("synthetic input", to: "codex", binding: TmuxAuthorityRig.binding,
                                      authority: rig.authority)
            #expect(pane.enters == (retry ? 2 : 1))
            #expect(harness.log.all == [retry ? .retried : .confirmed])
        }
    }

    @Test func currentAuthorityCannotSubmitAfterARebindBetweenEnters() async throws {
        let rig = try await TmuxAuthorityRig.make()
        let pane = ScriptedPane(
            afterEnter: [ScriptedPane.absorbedScreen, ScriptedPane.submittedScreen], rebindAfterEnter: true
        )
        let harness = SubmitHarness(pane, timing: Self.timing)
        let adapter: any Adapter = harness.adapter
        await #expect(throws: AdapterError.rebound("codex")) {
            try await adapter.deliver("synthetic input", to: "codex", binding: TmuxAuthorityRig.binding,
                                      authority: rig.authority)
        }
        #expect(pane.enters == 1)
        pane.restoreListing()
        await #expect(throws: AdapterError.inputPending(reason: .tainted)) {
            try await adapter.deliver("later input", to: "codex", binding: TmuxAuthorityRig.binding,
                                      authority: rig.authority)
        }
    }

    @Test func currentAuthorityStillRefusesPendingInput() async throws {
        let rig = try await TmuxAuthorityRig.make()
        let pane = ScriptedPane(baseline: ScriptedPane.typedScreen)
        let harness = SubmitHarness(pane, timing: Self.timing)
        let adapter: any Adapter = harness.adapter
        await #expect(throws: AdapterError.inputPending(reason: .staleInput)) {
            try await adapter.deliver("synthetic input", to: "codex", binding: TmuxAuthorityRig.binding,
                                      authority: rig.authority)
        }
        #expect(await harness.keys.isEmpty)
    }

    // #1544: valid framed-paste authority still admits paste and Enter in an allowed pane.
    @Test func currentAuthorityAdmitsFramedPasteAndEnter() async throws {
        let rig = try await TmuxAuthorityRig.make()
        let text = try PastedContent.frame(spoken: "synthetic input", pasted: "synthetic data")
        let adapter: any Adapter = rig.adapter
        let authority = rig.deliveryAuthority(classification: .framedPaste)
        try await adapter.deliver(text, to: "codex", binding: TmuxAuthorityRig.binding, authority: authority)
        #expect(rig.runner.pasted == [text])
        #expect(rig.runner.enters == 1)
        let buffer = try #require(rig.runner.calls.first { $0.first == "set-buffer" }?[2])
        let probe = ["if-shell", "-F", "-t", "%2", TmuxSubmissionTicket.isRawShellFormat,
                     "display-message -p \(TmuxSubmissionTicket.shellRefusalMarker)"]
        let writes = rig.runner.calls.filter { $0.first == "if-shell" }
        #expect(writes == [probe + ["paste-buffer -p -d -b \(buffer) -t %2"], probe + ["send-keys -t %2 Enter"]])
        #expect(!rig.runner.calls.contains { $0.first == "paste-buffer" || $0.first == "send-keys" })
        try await rig.send()
        #expect(rig.runner.enters == 2)
        #expect(rig.runner.calls.filter { $0.first == "send-keys" } == [["send-keys", "-t", "%2", "Enter"]])
        #expect(rig.runner.calls.filter { $0.first == "if-shell" } == writes)
    }

    @Test func unchangedAuthorityDeliversEverySanitizedLine() async throws {
        let rig = try await TmuxAuthorityRig.make()
        let outcome = try await rig.host.sendAuthorized(
            "one\ntwo", policyGeneration: rig.host.targetPolicy.snapshot(for: TmuxAuthorityRig.target),
            from: "test", expectedBinding: nil, context: nil
        )
        #expect(outcome == .delivered(["one", "two"]))
        #expect(rig.runner.pasted == ["one", "two"])
        #expect(rig.runner.enters == 2)
    }
}
