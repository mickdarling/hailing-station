import Foundation
import HailProtocol
import Testing
@testable import HailDaemonKit

/// Framed paste through a host session: capability, adapter support, sanitization and delivery policy.
@Suite struct PastedContentSessionTests {
    private struct Ready {
        let session: HostSession
        let host: HailHost
        let adapter: FakeAdapter
        let target: String
    }

    private func readySession(
        kind: String = "codex-owned", deviceCapabilities: [String] = [RequestRefusals.capability],
        tier: Tier = .open
    ) async throws -> Ready {
        let adapter = FakeAdapter(kind: kind, targets: [
            AdapterTarget(name: "a", binding: "binding-a"), AdapterTarget(name: "unallowed", binding: "binding-b")
        ])
        let registry = Registry()
        try await registry.register(adapter)
        let target = "\(kind):a"
        var policy = Policy()
        try policy.allow(target, binding: "binding-a", tier: tier)
        let host = try HailHost(registry: registry, store: InMemoryPolicyStore(policy))
        let session = HostSession(host: host, authorizer: PersonalTerminalAuthorizer())
        let hello = await session.receive(helloFrame(capabilities: deviceCapabilities))
        guard case .hello(let info) = try onlyControl(hello) else { throw TestSupportError.expectedOneControl }
        #expect(info.capabilities.contains(PastedText.capability))
        _ = await session.receive(sessionFrame(payload: .control(.select(targetID: target))))
        return Ready(session: session, host: host, adapter: adapter, target: target)
    }

    private func pasteFrame(_ spoken: String, _ pasted: String, to target: String) -> Frame {
        sessionFrame(target: target, payload: .text(TextPayload(text: spoken, pasted: PastedText(text: pasted))))
    }

    private func refusal(_ result: HostSessionResult) throws -> (ErrorCode, String)? {
        guard case .error(let code, let message, _) = try onlyControl(result) else { return nil }
        return (code, message)
    }

    @Test func aPasteIsDeliveredToAnAgentSessionAsOneFramedLinePastTheSpokenCap() async throws {
        let ready = try await readySession()
        let (session, adapter, target) = (ready.session, ready.adapter, ready.target)
        let pasted = String(repeating: "A synthetic paragraph of notes.\n", count: 200) // about 6 KB
        let result = await GuardBudgetClock.$current.withValue(.frozen) {
            await session.receive(pasteFrame("compare this", pasted, to: target))
        }
        #expect(result.frames.isEmpty)
        let framed = try PastedContent.frame(spoken: "compare this", pasted: pasted)
        #expect(framed.count > 2_000)
        let delivered = await adapter.deliveries.map { PastedContentTests.masked($0.text) }
        #expect(delivered == [PastedContentTests.masked(framed)])
    }

    /// Unsupported adapter kinds still refuse framed paste; ordinary text remains available.
    @Test(arguments: ["tmux-reply", "diagnostic-reply", "unknown"])
    func aPasteToAnUnsupportedAdapterKindIsRefused(kind: String) async throws {
        let ready = try await readySession(kind: kind)
        let (session, adapter, target) = (ready.session, ready.adapter, ready.target)
        let result = await session.receive(pasteFrame("compare this", "notes", to: target))
        let refused = try #require(try refusal(result))
        #expect(refused.0 == .pasteRefused)
        #expect(refused.1 == "pastes go only to agent sessions")
        #expect(await adapter.deliveries.isEmpty)
        // Spoken text alone still goes to that target as before.
        let spoken = await GuardBudgetClock.$current.withValue(.frozen) {
            await session.receive(sessionFrame(target: target, payload: .text(TextPayload(text: "compare this"))))
        }
        #expect(spoken.frames.isEmpty)
        #expect(await adapter.deliveries.count == 1)
    }

    @Test func aPastePastTheAgentTargetsCapIsRefusedWithAReason() async throws {
        let ready = try await readySession()
        let (session, adapter, target) = (ready.session, ready.adapter, ready.target)
        let note = String(repeating: "Synthetic line of notes.\n", count: 500) // about 12 KB
        let refused = try #require(try refusal(await session.receive(pasteFrame("", note, to: target))))
        #expect(refused.0 == .pasteRefused)
        #expect(refused.1.hasPrefix("pasted text is too large for this destination"))
        // The cap shown keeps room for the validation note.
        #expect(refused.1.hasSuffix("the limit is \(PayloadLimits.maxTextBytes - PastedContent.validationReserve)"))
        #expect(await adapter.deliveries.isEmpty)
    }

    @Test func aRefusedPasteSaysWhyAndDeliversNothing() async throws {
        let ready = try await readySession()
        let (session, adapter, target) = (ready.session, ready.adapter, ready.target)
        let result = await session.receive(pasteFrame("compare", "abc\u{202E}def", to: target))
        let refused = try #require(try refusal(result))
        #expect(refused.0 == .pasteRefused)
        #expect(refused.1 == "pasted text contains a bidirectional control; remove it and paste again")
        #expect(await adapter.deliveries.isEmpty)
    }

    /// A device that did not advertise `request_refusals` is answered with the old codes, as before (#608).
    @Test func aDeviceWithoutRequestRefusalsGetsTheOldCodes() async throws {
        let ready = try await readySession(deviceCapabilities: ["probe"])
        let refused = try #require(try refusal(await ready.session.receive(
            pasteFrame("compare", "abc\u{202E}def", to: ready.target)
        )))
        #expect(refused.0 == .malformed)
        let guarded = try #require(try refusal(await GuardBudgetClock.$current.withValue(.frozen) {
            await ready.session.receive(pasteFrame("delete it", "notes", to: ready.target))
        }))
        #expect(guarded.0 == .notAllowed)
    }

    @Test func spokenTextAloneKeepsTheSpokenCap() async throws {
        let ready = try await readySession()
        let (session, adapter, target) = (ready.session, ready.adapter, ready.target)
        let long = String(repeating: "word ", count: 500) // 2,500 characters: over the spoken 2,000
        let result = await session.receive(sessionFrame(target: target, payload: .text(TextPayload(text: long))))
        #expect(try refusal(result) != nil)
        #expect(await adapter.deliveries.isEmpty)
    }
}

extension PastedContentSessionTests {
    // #1535, owner direction 2026-11-30: an authorized tmux pane accepts framed paste and still receives clean text.
    @Test func anAuthorizedTmuxPasteStripsControlsAndBracketedPasteMarkers() async throws {
        let ready = try await readySession(kind: "tmux")
        let pasted = "\u{1B}[200~syn\u{07}thetic\u{7F} notes\u{1B}[201~"
        let result = await GuardBudgetClock.$current.withValue(.frozen) {
            await ready.session.receive(pasteFrame("look", pasted, to: ready.target))
        }
        #expect(result.frames.isEmpty)
        #expect(result.disposition == .keepOpen)
        let delivered = await ready.adapter.deliveries
        let expected = try PastedContent.frame(spoken: "look", pasted: "synthetic notes")
        #expect(delivered.map(\.target) == ["a"])
        #expect(delivered.map { PastedContentTests.masked($0.text) } == [PastedContentTests.masked(expected)])
    }

    @Test func aFramedTmuxPasteIsRefusedDuringLockdown() async throws {
        let ready = try await readySession(kind: "tmux")
        _ = await ready.host.engageLockdown(reason: "synthetic")
        let result = await ready.session.receive(pasteFrame("look", "synthetic notes", to: ready.target))
        #expect(try onlyControl(result) == .error(code: .lockdown, message: "target action was refused"))
        #expect(await ready.adapter.deliveries.isEmpty)
    }

    @Test func aFramedTmuxPasteIsRefusedForAnUnauthorizedTarget() async throws {
        let ready = try await readySession(kind: "tmux")
        let target = "tmux:unallowed"
        let selection = await ready.session.receive(sessionFrame(payload: .control(.select(targetID: target))))
        #expect(try onlyControl(selection) == .error(
            code: .notAllowed, message: "target is unavailable or not allowed"
        ))
        let result = await ready.session.receive(pasteFrame("look", "synthetic notes", to: target))
        #expect(try onlyControl(result) == .error(
            code: .pasteRefused, message: "select the destination before speaking"
        ))
        #expect(await ready.adapter.deliveries.isEmpty)
    }

    @Test func aFramedTmuxPasteOverTheByteLimitIsRefused() async throws {
        let ready = try await readySession(kind: "tmux")
        // The raw body is below the wire cap, but each character takes six bytes once framed.
        let pasted = String(repeating: "<", count: 9_000)
        #expect(pasted.utf8.count < PayloadLimits.maxPastedTextBytes)
        let result = await ready.session.receive(pasteFrame("look", pasted, to: ready.target))
        let refused = try #require(try refusal(result))
        #expect(refused.0 == .pasteRefused)
        #expect(refused.1.hasPrefix("pasted text is too large for this destination"))
        #expect(refused.1.hasSuffix("the limit is \(PastedContent.maxFramedBytes - PastedContent.validationReserve)"))
        #expect(await ready.adapter.deliveries.isEmpty)
    }

    @Test(arguments: [Tier.confirm, .locked])
    func aFramedTmuxPasteStillAppliesTheTargetTier(tier: Tier) async throws {
        let ready = try await readySession(kind: "tmux", tier: tier)
        let result = await GuardBudgetClock.$current.withValue(.frozen) {
            await ready.session.receive(pasteFrame("look", "synthetic notes", to: ready.target))
        }
        let reason = tier == .confirm ? "target requires confirmation at the Mac" : "target action was refused"
        #expect(try onlyControl(result) == .error(code: .pasteRefused, message: reason))
        #expect(await ready.adapter.deliveries.isEmpty)
    }
}
