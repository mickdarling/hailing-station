import HailProtocol
import Testing
@testable import HailDaemonKit

@Suite struct TmuxPasteClassificationTests {
    @Test func ticketCommandPairFollowsExplicitClassification() throws {
        let pane = TmuxAdapter.Session(id: "$2", created: "1758230001", paneID: "%2", panePID: "502", name: "codex")
        let ordinary = TmuxDeliveryControl(target: pane.name, directClassification: .ordinary)
        let plain = TmuxSubmissionTicket(control: ordinary, executable: "tmux", base: [], session: pane,
                                           buffer: "hail-fixture", payload: PastedContent.begin("synthetic"))
        #expect(plain.paste == ["paste-buffer", "-p", "-d", "-b", "hail-fixture", "-t", "%2"])
        #expect(plain.enter == ["send-keys", "-t", "%2", "Enter"])

        let authority = try TmuxPasteEchoFixture.framedAuthority(for: pane)
        let framed = TmuxDeliveryControl(target: pane.name, authority: authority)
        let guarded = TmuxSubmissionTicket(control: framed, executable: "tmux", base: [], session: pane,
                                             buffer: "hail-fixture", payload: "synthetic text without a marker")
        let probe = ["if-shell", "-F", "-t", "%2", TmuxSubmissionTicket.isRawShellFormat,
                     "display-message -p \(TmuxSubmissionTicket.shellRefusalMarker)"]
        #expect(guarded.paste == probe + ["paste-buffer -p -d -b hail-fixture -t %2"])
        #expect(guarded.enter == probe + ["send-keys -t %2 Enter"])
    }

    @Test func framedClassificationWithoutAuthorityLaunchesNoTmuxCommands() async throws {
        let rig = try await TmuxAuthorityRig.make()
        let text = try PastedContent.frame(spoken: "summarise this", pasted: "synthetic notes")
        let control = TmuxDeliveryControl(target: "codex", directClassification: .framedPaste)
        await #expect(throws: AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)) {
            try await rig.adapter.enqueueDelivery(text, binding: TmuxAuthorityRig.binding, control: control)
        }
        #expect(rig.runner.calls.isEmpty)
        #expect(rig.runner.pasted.isEmpty)
        #expect(rig.runner.input.isEmpty)
        #expect(rig.runner.enters == 0)
    }
}

extension TmuxPasteAgentTests {
    @Test(.frozenGuardBudget) func directMarkerPrefixedTextSubmitsInAnAuthorizedRawShell() async throws {
        try await withPane("sh") { adapter, pane in
            let host = try await pasteClassificationHost(adapter, pane: pane)
            // Redirection fails before command lookup. The diagnostic proves the shell received Enter.
            let text = PastedContent.begin("synthetic-ordinary") + " < /dev/null/synthetic"
            #expect(try await host.send(text, to: "tmux:target") == .delivered([text]))
            #expect(try await eventually {
                let screen = try await adapter.capture("target")
                return screen.contains(text) && screen.contains("/dev/null/synthetic:")
            })
        }
    }

    @Test(.frozenGuardBudget, arguments: ["sh", "cat"])
    func sessionFramedPasteRefusesRawShellAndSubmitsInNonShell(foreground: String) async throws {
        try await withPane(foreground) { adapter, pane in
            let target = "tmux:target"
            let host = try await pasteClassificationHost(adapter, pane: pane)
            let session = HostSession(host: host, authorizer: PersonalTerminalAuthorizer())
            _ = await session.receive(helloFrame(capabilities: [RequestRefusals.capability]))
            _ = await session.receive(sessionFrame(payload: .control(.select(targetID: target))))
            let before = try #require(await adapter.observePane(pane.paneID))
            let result = await session.receive(sessionFrame(target: target, payload: .text(TextPayload(
                text: "summarise this", pasted: PastedText(text: "synthetic notes")
            ))))
            #expect(result.disposition == .keepOpen)
            if foreground == "sh" {
                #expect(try onlyControl(result) == .error(code: .pasteRefused, message: PastedContent.agentOnlyRefusal))
                #expect(await adapter.observePane(pane.paneID) == before)
                #expect(await adapter.lastTails[pane.paneID] == nil)
            } else {
                #expect(result.frames.isEmpty)
                #expect(try await eventually {
                    let screen = try await adapter.capture("target")
                    return PastedContentTests.occurrences(of: PastedContent.begin(""), in: screen) == 2
                        && PastedContentTests.occurrences(of: "User request: summarise this", in: screen) == 2
                })
            }
        }
    }

    private func pasteClassificationHost(_ adapter: TmuxAdapter, pane: TmuxAdapter.Session) async throws -> HailHost {
        let registry = Registry()
        try await registry.register(adapter)
        var policy = Policy()
        try policy.allow("tmux:target", binding: pane.binding, tier: .open)
        return try HailHost(registry: registry, store: InMemoryPolicyStore(policy))
    }
}
