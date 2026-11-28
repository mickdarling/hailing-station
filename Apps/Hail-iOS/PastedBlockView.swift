import HailCore
import SwiftUI

extension ConversationChatView {
    /// The message's own words and, on the device's own sent turn, its paste (#608). Only `noteSent` records a paste,
    /// so a host frame never renders one.
    @ViewBuilder
    func messageContent(_ entry: ConversationEntry, segments: [MessageSegment], isYou: Bool) -> some View {
        if !entry.text.isEmpty {
            Text(Self.linked(segments)).classicTranscriptFont(messageFont)
                .foregroundStyle(
                    (entry.overheard || entry.notSent) ? Color.secondary : isYou ? Color.white : Color.primary
                )
                .tint((entry.overheard || entry.notSent) ? Color.secondary : isYou ? Color.white : Color.accentColor)
                // The words Haili spoke aloud are in a speech style, set apart from the unspoken details (#606).
                .italic(entry.overheard || (entry.speaker == .haili && entry.spoken))
        }
        if isYou, !entry.overheard, let pasted = entry.pasted {
            PastedBlockView(text: pasted, state: entry.pasteState)
        }
    }

    /// What Copy, Share and Select Text act on: the spoken words, or the paste on a paste-only turn.
    static func copyable(_ entry: ConversationEntry) -> String {
        entry.text.isEmpty ? entry.pasted ?? "" : entry.text
    }

    @ViewBuilder
    func pasteActions(_ entry: ConversationEntry) -> some View {
        if let pasted = entry.pasted {
            Button("Copy Pasted Text", systemImage: "doc.on.clipboard") { StationPlatform.copy(pasted) }
        }
    }

    /// The bubble's label for the user's own sent turn with a paste; nil for every other entry.
    static func youSaid(_ entry: ConversationEntry) -> String? {
        guard entry.speaker == .you, !entry.overheard, entry.pasted != nil else { return nil }
        return entry.text.isEmpty ? "You pasted" : "You said, with a paste"
    }
}

/// A paste the user sent (#608), shown in its own block inside their message, apart from what they said. A long paste
/// starts collapsed to its first lines with Show All. Plain text: links in it are not made tappable, previewed or
/// fetched.
struct PastedBlockView: View {
    let text: String
    /// Pending until a reply for the destination arrives. A refusal is not shown here: the conversation's
    /// request-refusal line (Part 11) shows and announces the Mac's reason once, and the paste goes back on its card.
    var state: ConversationEntry.PasteState?
    var redesigned = false
    @Environment(\.classicPasteFont) private var pasteFont

    var body: some View {
        TranscriptPasteBlock(text: text, state: state, font: pasteFont, redesigned: redesigned)
    }
}

struct TranscriptPasteBlock: View {
    let text: String
    let state: ConversationEntry.PasteState?
    let font: Font
    let redesigned: Bool
    @Environment(\.activeStationPalette) private var palette
    @State private var expanded = false

    private var stateLine: String? { state == .pending ? "Waiting for the Mac" : nil }

    private var isLong: Bool { PastedDraft.isLong(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                PastedDraft.lineCount(text) == 1 ? "Pasted" : "Pasted · \(PastedDraft.lineCount(text)) lines",
                systemImage: "doc.on.clipboard"
            )
            .stationTranscriptFont(.caption2, style: .caption2, scaleWithAppearance: redesigned)
            .fontWeight(.semibold)
            .foregroundStyle(palette.map { AnyShapeStyle($0[.textSecondary]) } ?? AnyShapeStyle(.secondary))
            Text(verbatim: expanded || !isLong ? text : PastedDraft.preview(text))
                .font(font)
                .foregroundStyle(palette.map { AnyShapeStyle($0[.textPrimary]) } ?? AnyShapeStyle(.primary))
                .frame(maxWidth: .infinity, alignment: .leading)
                // VoiceOver reads the whole paste as the value, collapsed or not.
                .accessibilityLabel("Pasted text")
                .accessibilityValue(text)
            if let stateLine {
                Text(stateLine)
                    .stationTranscriptFont(.caption, style: .caption1, scaleWithAppearance: redesigned)
                    .foregroundStyle(palette.map { AnyShapeStyle($0[.textSecondary]) } ?? AnyShapeStyle(.secondary))
                    .accessibilityIdentifier("station.chat.paste.state")
            }
            if isLong {
                Button(expanded ? "Show Less" : "Show All") {
                    withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() }
                }
                .stationTranscriptFont(.caption, style: .caption1, scaleWithAppearance: redesigned)
                .fontWeight(.semibold)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("station.chat.paste.toggle")
            }
        }
        .padding(10)
        .background(palette.map { AnyShapeStyle($0[.surface]) } ?? AnyShapeStyle(.background),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("station.chat.paste")
    }
}
