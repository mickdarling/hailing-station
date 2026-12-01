#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1))) struct TmuxSubmissionAdmissionTests {
    enum Retirement: CaseIterable { case peer, policy, caller }

    // #1544: retirement coverage exercises both explicit classifications.
    @Test(arguments: Retirement.allCases, [false, true])
    func admittedPasteCompletesBeforeTheNextSubmissionIsRefused(retirement: Retirement, framed: Bool) async throws {
        let fixture = try SlowTmuxCommandFixture()
        defer { fixture.release() }
        let rig = try submissionRig(fixture)
        let text = framed ? try PastedContent.frame(spoken: "synthetic input", pasted: "synthetic data")
            : "synthetic input"
        let authority = rig.deliveryAuthority(classification: framed ? .framedPaste : .ordinary)
        let delivery = Task {
            try await rig.adapter.deliver(text, to: "codex", binding: SlowTmuxCommandFixture.binding,
                                          authority: authority)
        }
        try await fixture.wait("paste-started")
        switch retirement {
        case .peer: rig.peer.retire()
        case .policy: rig.policy.retire("tmux:codex")
        case .caller: delivery.cancel()
        }
        // Retirement/cancellation has returned while the admitted child is still at its barrier.
        #expect(!fixture.exists("paste-finished"))
        #expect(!fixture.exists("entered"))
        fixture.release()
        try await delivery.value
        #expect(fixture.lines("writes") == ["paste", "enter"])
        #expect(!fixture.exists("timed-out"))
        #expect(!rig.log.all.contains { $0.event == "tmux_policy_retired_unsent" || $0.event == "tmux_input_pending" })
        #expect(rig.log.all.contains { $0.event == "tmux_submit" })
        let launches = fixture.lines("launches").count
        let next = Task {
            if retirement == .caller { withUnsafeCurrentTask { $0?.cancel() } }
            try await rig.adapter.deliver("next input", to: "codex", binding: SlowTmuxCommandFixture.binding,
                                          authority: rig.authority)
        }
        await #expect(throws: (any Error).self) { try await next.value }
        #expect(fixture.lines("launches").count == launches)
        // A fresh delivery proves the pane has no sticky taint, independent of the retired grant.
        try fixture.mark("no-barrier")
        try await rig.adapter.deliver("clean evidence", to: "codex", binding: SlowTmuxCommandFixture.binding)
        #expect(fixture.lines("writes") == ["paste", "enter", "paste", "enter"])
        #expect(!rig.log.all.contains { $0.event == "tmux_input_pending" })
    }

    // #1544: the pre-launch barrier covers both explicit classifications.
    @Test(arguments: Retirement.allCases, [false, true])
    func retirementImmediatelyBeforeLaunchStartsNoWritingChild(retirement: Retirement, framed: Bool) async throws {
        let fixture = try SlowTmuxCommandFixture()
        let gate = RecipientPublicationGate(timeout: .seconds(15))
        defer { gate.release(); fixture.release() }
        let runner = ProcessCommandRunner(beforeLaunch: { arguments in
            if arguments.contains("paste-buffer") || arguments.last?.hasPrefix("paste-buffer ") == true {
                _ = gate.block(onDedicatedQueue: true)
            }
        })
        let rig = try submissionRig(fixture, runner: runner)
        let text = framed ? try PastedContent.frame(spoken: "synthetic input", pasted: "synthetic data")
            : "synthetic input"
        let authority = rig.deliveryAuthority(classification: framed ? .framedPaste : .ordinary)
        let sending = Task {
            try await rig.adapter.deliver(text, to: "codex", binding: SlowTmuxCommandFixture.binding,
                                          authority: authority)
        }
        try await gate.waitEntered()
        let launches = fixture.lines("launches").count
        switch retirement {
        case .peer: rig.peer.retire()
        case .policy: rig.policy.retire("tmux:codex")
        case .caller: sending.cancel()
        }
        gate.release()
        await #expect(throws: (any Error).self) { try await sending.value }
        #expect(!gate.timedOut)
        #expect(fixture.lines("writes").isEmpty)
        #expect(fixture.lines("launches").count == launches + 1) // unused buffer deletion only
        #expect(fixture.exists("deleted"))
        #expect(rig.log.all.isEmpty)
    }

    // #1544: both explicit classifications exercise the admitted retry.
    @Test(arguments: [false, true])
    func admittedSubmissionKeepsItsConditionalRetryAfterRetirement(framed: Bool) async throws {
        let fixture = try SlowTmuxCommandFixture()
        defer { fixture.release() }
        try fixture.mark("retry")
        let rig = try submissionRig(fixture)
        let text = framed ? try PastedContent.frame(spoken: "synthetic input", pasted: "synthetic data")
            : "synthetic input"
        let authority = rig.deliveryAuthority(classification: framed ? .framedPaste : .ordinary)
        let sending = Task {
            try await rig.adapter.deliver(text, to: "codex", binding: SlowTmuxCommandFixture.binding,
                                          authority: authority)
        }
        try await fixture.wait("paste-started")
        rig.peer.retire()
        fixture.release()
        try await sending.value
        #expect(fixture.lines("writes") == ["paste", "enter", "enter"])
        #expect(rig.log.all.contains { $0.event == "tmux_submit" && $0.detail.contains("retried") })
        let launches = fixture.lines("launches").count
        await #expect(throws: (any Error).self) {
            try await rig.adapter.deliver("next input", to: "codex", binding: SlowTmuxCommandFixture.binding,
                                          authority: rig.authority)
        }
        #expect(fixture.lines("launches").count == launches)
    }

    @Test func postLaunchAuthorityErrorRetainsExecutionEvidenceWithoutRetry() async throws {
        let fixture = try SlowTmuxCommandFixture()
        try fixture.mark("no-barrier")
        let rig = try submissionRig(fixture)
        let gate = DeliveryAdmission.Gate(validate: {}, perform: { operation in
            try operation()
            throw HostError.denied(.notAllowed("tmux:codex"))
        })
        let authority = DeliveryAuthority(admission: DeliveryAdmission(gates: [.targetPolicy: gate]))
        let failure = HeldSendFailure()
        failure.willHandoff()
        await #expect(throws: AdapterError.deliveryFailed("command launch completion was not confirmed")) {
            do {
                try await rig.adapter.deliver("synthetic input", to: "codex", binding: SlowTmuxCommandFixture.binding,
                                              authority: authority)
            } catch {
                failure.record(error)
                throw error
            }
        }
        #expect(failure.didAttemptHandoff)
        #expect(fixture.lines("writes") == ["paste"])
        #expect(await rig.adapter.lastTails["%2"] == PayloadTail("synthetic input"))
        await #expect(throws: AdapterError.inputPending(reason: .tainted)) {
            try await rig.adapter.deliver("later input", to: "codex", binding: SlowTmuxCommandFixture.binding)
        }
        #expect(fixture.lines("writes") == ["paste"])
    }
}

extension TmuxSubmissionAdmissionTests {
    enum Failure: CaseIterable { case enter, dialog, binding }
    // #1544: the sticky pending-input checks use framed-paste authority.
    @Test(arguments: Failure.allCases)
    func admittedFailuresKeepStickyPendingInput(failure: Failure) async throws {
        let fixture = try SlowTmuxCommandFixture()
        defer { fixture.release() }
        let rig = try submissionRig(fixture)
        let text = try PastedContent.frame(spoken: "synthetic input", pasted: "synthetic data")
        let authority = rig.deliveryAuthority(classification: .framedPaste)
        let sending = Task {
            try await rig.adapter.deliver(text, to: "codex", binding: SlowTmuxCommandFixture.binding,
                                          authority: authority)
        }
        try await fixture.wait("paste-started")
        let marker = switch failure {
        case .enter: "enter-fails"
        case .dialog: "dialog"
        case .binding: "rebound"
        }
        try fixture.mark(marker)
        fixture.release()
        await #expect(throws: AdapterError.self) { try await sending.value }
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(marker))
        let writes = fixture.lines("writes")
        #expect(writes == (failure == .enter ? ["paste", "enter"] : ["paste"]))
        await #expect(throws: AdapterError.inputPending(reason: .tainted)) {
            try await rig.adapter.deliver("later input", to: "codex", binding: SlowTmuxCommandFixture.binding)
        }
        #expect(fixture.lines("writes") == writes)
        #expect(rig.log.all.last?.event == "tmux_input_pending")
    }
}
#endif
