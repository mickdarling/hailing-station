#if os(macOS)
import AppKit
import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
struct MacSessionComposerTests {
    @Test func nativeEditorOnlySubmitsOnPlainReturn() {
        let editor = MacMessageEditor.Editor(frame: NSRect(x: 0, y: 0, width: 240, height: 48))
        var submissions: [String] = []
        var inserted = ""
        editor.change = { inserted = $0 }
        editor.submit = { submissions.append(inserted) }
        editor.insertText("first", replacementRange: editor.selectedRange())
        editor.handleReturn(shift: true)
        editor.insertText("second", replacementRange: editor.selectedRange())
        #expect(inserted == "first\nsecond" && submissions.isEmpty)
        editor.handleReturn(shift: false)
        #expect(submissions == ["first\nsecond"])
    }

    @Test func explicitSendDuringDictationLeavesConfirmedPrivacyAndStreamIntact() async throws {
        let rig = try AmbientReconnectRig()
        rig.capabilities.append("send_text")
        let probe = DictationFixture()
        let monitor = probe.monitor()
        rig.echoGuard = probe.guarder
        try await rig.start()
        try await rig.confirmInitialPrivacy()
        let selection = TalkDestinationID(endpointID: rig.endpoint.id, targetID: rig.target.id)
        let recipient = try #require(rig.store.talkBinding(for: selection))
        monitor.setEnabled(true)
        probe.callback?(true)
        let draft = MacSessionDraft()
        draft.edit("synthetic input", to: recipient)
        try await rig.feed()
        try await waitUntil { try await rig.socket.sentFrames().contains { frame in
            if case .audio = frame.payload { return true }
            return false
        } }
        let before = try await rig.socket.sentFrames()
        for frame in before {
            if case .text = frame.payload { Issue.record("Insertion must never send") }
            if case .audio(let audio) = frame.payload { #expect(audio.bytes.allSatisfy { $0 == 0 }) }
        }
        #expect(rig.store.privacySwitch(rig.endpoint.id).isPrivate && monitor.isPaused)
        let send = try #require(draft.submit(to: recipient, via: rig.store))
        #expect(draft.submit(to: recipient, via: rig.store) == nil)
        await send.value
        #expect(draft.text.isEmpty && monitor.isPaused)
        try await probe.settle(monitor)
        #expect(rig.store.privacySwitch(rig.endpoint.id).isPrivate && rig.controller.isListening)
        #expect(rig.capture.startCount == 1 && rig.capture.stopCount == 0)
        let frames = try await rig.socket.sentFrames()
        #expect(!frames.contains { $0.payload == .control(.setPrivacy(on: false)) })
        let messages = frames.filter { if case .text = $0.payload { return true }; return false }
        #expect(messages.count == 1 && messages.first?.target == rig.target.id)
        #expect(messages.first?.payload == .text(TextPayload(text: "synthetic input")))
        await rig.close()
    }

    @Test func newlineUsesOnePasteAndNeverMultipleSubmissions() async throws {
        let host = try await TalkDestinationStoreFixture.make()
        try await host.select("a")
        let target = try host.binding("a")
        let draft = MacSessionDraft()
        draft.edit("   \n", to: target)
        #expect(draft.submit(to: target, via: host.store) == nil)
        draft.edit("first\nsecond", to: target)
        #expect(try await host.socket.transcripts().isEmpty)
        await draft.submit(to: target, via: host.store)?.value
        let expected = TextPayload(text: "", pasted: PastedText(text: "first\nsecond"))
        #expect(try await host.socket.transcripts() == [expected])
        #expect(draft.text.isEmpty && draft.problem == nil)
        await host.store.disconnect(host.host.id)
    }

    @Test func reselectingEvenTheSameTargetNeedsExplicitReaddress() async throws {
        let host = try await TalkDestinationStoreFixture.make()
        try await host.select("a")
        let old = try host.binding("a")
        let draft = MacSessionDraft()
        draft.edit("draft", to: old)
        try await host.select("b")
        let other = try host.binding("b")
        #expect(!draft.canSend(to: other))
        try await host.select("a")
        let current = try host.binding("a")
        #expect(!draft.canSend(to: current))
        await draft.submit(to: old, via: host.store)?.value
        #expect(draft.text == "draft" && draft.problem != nil)
        #expect(try await host.socket.transcripts().isEmpty)
        draft.readdress(to: current)
        await draft.submit(to: current, via: host.store)?.value
        #expect(try await host.socket.transcripts() == [TextPayload(text: "draft")])
        await host.store.disconnect(host.host.id)
    }

    @Test func unsupportedMultilineKeepsDraft() async throws {
        let rig = try AmbientReconnectRig()
        rig.capabilities.append("send_text")
        try await rig.start(listening: false)
        let selection = TalkDestinationID(endpointID: rig.endpoint.id, targetID: rig.target.id)
        let target = try #require(rig.store.talkBinding(for: selection))
        let draft = MacSessionDraft()
        draft.edit("first\nsecond", to: target)
        await draft.submit(to: target, via: rig.store)?.value
        #expect(draft.problem != nil && draft.text == "first\nsecond")
        let frames = try await rig.socket.sentFrames()
        #expect(!frames.contains { if case .text = $0.payload { return true }; return false })
        await rig.close()
    }
}
#endif
