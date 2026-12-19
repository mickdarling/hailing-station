#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import HailCore

/// Exercise the shared SwiftUI renderer with a short height proposal, without fixing the test host's height.
@MainActor
struct ReplyCardLayoutTests {
    private func measure(_ source: String, width: CGFloat = 180, height: CGFloat = 32,
                         presentation: ReplyMetadataView.Presentation = .message) -> CGSize {
        _ = NSApplication.shared
        let card = ReplyMetadataView(source: source, blocks: MessageMarkdown.blocks(source),
                                     presentation: presentation)
        return NSHostingController(rootView: card).sizeThatFits(in: CGSize(width: width, height: height))
    }

    @Test(arguments: ["# ", "## ", "", "- parent\n  - ", "1. parent\n   12. ", "> "])
    func proseKeepsEveryWrappedLine(prefix: String) {
        let source = prefix + String(repeating: "Read the complete release checklist. ", count: 6)
        for style in [ReplyMetadataView.Presentation.classic, .message, .details] {
            let short = measure(source, presentation: style)
            let full = measure(source, height: 2_000, presentation: style)
            #expect(short.width <= 180)
            #expect(short.height > measure(prefix + "Short", presentation: style).height)
            #expect(abs(short.height - full.height) < 1)
        }
    }

    @Test func wideTableStacksItsColumnsAndWrapsLongValues() {
        let header = "| Destination | Verification | Result |\n| --- | --- | --- |\n"
        let compact = header + "| Workbench | Checklist | Passed |"
        let narrow = measure(compact)
        let wide = measure(compact, width: 640)
        #expect(narrow.width <= 180)
        #expect(narrow.height > wide.height)
        let value = String(repeating: "Verify the complete checklist. ", count: 6)
        let long = header + "| Workbench | \(value) | Passed |"
        let wrapped = measure(long)
        #expect(wrapped.width <= 180)
        // The stacked record needs at least the wrapped value and a line each for the other two fields.
        let lineHeight = measure("Passed").height
        #expect(wrapped.height >= measure(value, height: 2_000).height + 2 * lineHeight)
        #expect(abs(wrapped.height - measure(long, height: 2_000).height) < 1)
    }

    @Test func wideTableWithoutRecordsKeepsItsHeader() {
        let header = "| Destination | Verification instructions | Result |\n| --- | --- | --- |"
        for source in [header, header + "\n| | | |"] {
            let size = measure(source)
            #expect(size.width <= 180)
            #expect(size.height > 32)
        }
    }

    @Test func longCodePathWrapsByDefault() {
        let path = String(repeating: "component", count: 32)
        let source = "```sh\ncat ./\(path)/tail.txt\n```"
        let narrow = measure(source)
        #expect(narrow.width <= 180)
        #expect(narrow.height > 2 * measure(source, width: 640).height)
        #expect(abs(narrow.height - measure(source, height: 2_000).height) < 1)
    }

    @Test func transcriptRowReservesSpaceForBothReplyAndDetails() {
        _ = NSApplication.shared
        let words = String(repeating: "Review the complete release checklist. ", count: 6)
        var reply = ConversationEntry(id: "reply", speaker: .haili, text: "- \(words)",
                                      endpointID: "fixture", targetID: "session", date: .now)
        reply.metadata = "## \(words)"
        let row = TranscriptEntryView(entry: reply, turn: TranscriptTurn(entry: reply, sessionName: "Session"),
                                      segments: [], audioProblem: nil, copy: { _ in }, present: { _ in })
            .environment(\.stationTheme, .astra)
        let host = NSHostingController(rootView: row)
        let narrow = host.sizeThatFits(in: CGSize(width: 260, height: 80))
        // The reply's 28-point trailing gutter is outside the two independently measured blocks.
        let message = measure(reply.text, width: 260 - 28, height: 2_000)
        let details = measure("## " + words, width: 260 - 28, height: 2_000, presentation: .details)
        #expect(narrow.width <= 260)
        #expect(narrow.height >= message.height + details.height)
    }
}
#endif
