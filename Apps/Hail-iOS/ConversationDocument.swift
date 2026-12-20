import HailCore
import SwiftUI

/// Transcript rows share the station's playback controller through the SwiftUI environment.
struct ConversationDocument: View {
    let allEntries: [ConversationEntry]
    let hostName: String?
    let sessions: [String: String]
    let audioProblem: @MainActor (String) -> String?
    let copy: (String) -> Void
    @Environment(\.stationPalette) private var palette
    @Environment(ReplyPlaybackController.self) private var playback: ReplyPlaybackController?
    @State private var links = MessageSegmentCache()
    @State private var sheet: TranscriptSheet?

    var body: some View {
        TranscriptScrollView { showReply in
            VStack(alignment: .leading, spacing: 18) {
                heading(allEntries, showReply: showReply)
                if let playback, let owner = playback.livePlaybackOwnerID,
                   playback.controlsOwner(in: allEntries) == nil {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Shared playback").font(.caption)
                        TranscriptPlaybackActions(id: owner, playback: playback, offersReplay: false)
                            .environment(\.transcriptPlaybackOwner, owner)
                    }
                }
                if allEntries.isEmpty {
                    Text("Tap to talk. What you say and Haili’s replies appear here.")
                        .stationTranscriptFont(.body, style: .body)
                        .foregroundStyle(palette[.textSecondary])
                }
                turns(allEntries)
                    .environment(\.transcriptPlaybackOwner, playback?.controlsOwner(in: allEntries))
            }
            .frame(maxWidth: 1_100, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        }
        .tint(palette[.brand])
        .foregroundStyle(palette[.textPrimary], palette[.textSecondary])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("station.chat")
        .sheet(item: $sheet) { selection in sheetContent(selection) }
    }

    private func heading(_ entries: [ConversationEntry], showReply: @escaping (String) -> Void) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Conversation").stationTranscriptFont(.title3, style: .title3).bold()
                    .accessibilityAddTraits(.isHeader)
                Text("Speak naturally. Keep the details here.").stationTranscriptFont(.caption, style: .caption1)
                    .foregroundStyle(palette[.textSecondary])
            }
            Spacer()
            let replies = entries.filter { $0.speaker == .haili && !$0.notice }
            if !replies.isEmpty {
                Menu {
                    ForEach(replies.reversed()) { entry in
                        Button { showReply(entry.id) } label: {
                            Text("\(entry.source ?? sessions[entry.targetID] ?? entry.targetID) · "
                                 + ChatTimestamps.header(for: entry.date))
                        }
                    }
                } label: {
                    Label("Reply history", systemImage: "list.bullet").font(.caption)
                }
                .buttonStyle(.borderless)
                .fixedSize()
            }
        }
    }

    private func turns(_ entries: [ConversationEntry]) -> some View {
        let starts = ChatTimestamps.groupStarts(entries.map(\.date))
        return VStack(alignment: .leading, spacing: 19) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                VStack(alignment: .leading, spacing: 17) {
                    if starts.contains(index) { divider(entry.date) }
                    TranscriptEntryView(entry: entry, turn: turn(entry), segments: links.segments(for: entry),
                                        audioProblem: audioProblem(entry.id),
                                        copy: copy, present: { [sheet = $sheet] in sheet.wrappedValue = $0 })
                }
                .id(entry.id)
            }
        }
        .scrollTargetLayout()
    }

    private func divider(_ date: Date) -> some View {
        HStack(spacing: 12) {
            Rectangle().fill(palette[.separator]).frame(height: 1)
            Text(ChatTimestamps.header(for: date, separator: " · "))
                .stationTranscriptFont(.caption2, style: .caption2).foregroundStyle(palette[.textSecondary]).fixedSize()
            Rectangle().fill(palette[.separator]).frame(height: 1)
        }.accessibilityAddTraits(.isHeader)
    }

    private func turn(_ entry: ConversationEntry) -> TranscriptTurn {
        TranscriptTurn(entry: entry, sessionName: sessions[entry.targetID])
    }

    private func sheetContent(_ selection: TranscriptSheet) -> some View {
        NavigationStack {
            Group {
                if let entry = allEntries.first(where: { $0.id == selection.entryID }) {
                    switch selection {
                    case .details: deliveryDetails(entry)
                    case .selection: SelectableText(text: ConversationChatView.copyable(entry)).padding()
                            .navigationTitle("Select Text")
                    }
                } else { Text("This turn is no longer in the conversation.") }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil } } }
        }
        .frame(minWidth: 280, minHeight: 240)
        .presentationDetents([.medium, .large])
    }

    private func deliveryDetails(_ entry: ConversationEntry) -> some View {
        Form {
            if let hostName { LabeledContent("Mac", value: hostName) }
            LabeledContent("Session", value: entry.source ?? sessions[entry.targetID] ?? entry.targetID)
            LabeledContent("Reply time", value: ChatTimestamps.header(for: entry.date))
        }
        .formStyle(.grouped)
        .navigationTitle("Delivery details")
        .accessibilityIdentifier("station.transcript.delivery")
    }
}
