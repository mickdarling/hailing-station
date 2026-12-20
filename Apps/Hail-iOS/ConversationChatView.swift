import HailCore
import SwiftUI

/// The station chat (#288): what you said and what Haili replied, newest at the bottom, scrolling to each new
/// message. The reply that owns the player shows its status and Pause, Replay and Mute.
struct ConversationChatView: View {
    let allEntries: [ConversationEntry]
    /// The target whose thread this is: another session's reply placed here is labelled (#636), the same reply in
    /// its own session's thread is not.
    let threadTargetID: String?
    @Bindable var playback: ReplyPlaybackController
    @Environment(\.classicNoticeFont) private var noticeFont
    @Environment(\.classicMessageFont) var messageFont
    /// Overheard remarks (#398) appear only when the user chose to show them.
    @AppStorage(OverheardSettingsView.showKey) private var showsOverheard = false
    @AppStorage(OverheardSettingsView.whoseKey) private var overheardWhose = "owner"
    @State private var selecting: ConversationEntry? // The message open for selecting part of it (#412).
    @State private var links = MessageSegmentCache() // Each message's links, parsed once per text (#641 review).

    init(entries: [ConversationEntry], threadTargetID: String? = nil, playback: ReplyPlaybackController) {
        allEntries = entries
        self.threadTargetID = threadTargetID
        self.playback = playback
    }

    /// Overheard entries only while shown, and only within the current choice: narrowing to "Just me" hides other
    /// speakers' remarks already received, not just future ones.
    private var entries: [ConversationEntry] {
        allEntries.filter { entry in
            !entry.overheard || (showsOverheard && (overheardWhose == "everyone" || entry.speaker == .you))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("Conversation", systemImage: "bubble.left.and.bubble.right")
                    .font(.headline)
                Spacer(minLength: 8)
            }
            // Keep shared controls below the title, clear of the expanded chat toggle.
            if let owner = playback.playbackOwnerID, playback.controlsOwner(in: entries) == nil {
                sharedControls(for: owner)
            } else if playback.playbackOwnerID == nil, playback.isMuted {
                Button {
                    if playback.isMuted { playback.toggleMute() }
                } label: {
                    Label("Unmute", systemImage: "speaker.wave.2.fill").frame(minHeight: 44)
                }
                .accessibilityIdentifier("station.transcript.mute")
            }
            ScrollView {
                VStack(spacing: 10) { // Not lazy (#428): the log holds at most 200 messages.
                    if entries.isEmpty {
                        Text("Tap to talk. What you say and Haili's replies appear here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // A header where each group starts, and each entry's own time on a swipe or hover (#766).
                    let starts = ChatTimestamps.groupStarts(entries.map(\.date))
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if starts.contains(index) { ChatGroupHeader(date: entry.date) }
                        TimedChatRow(date: entry.date) {
                            entryRow(entry, notice: notice, bubble: bubble)
                        }
                        .id(entry.id)
                    }
                }
                .padding(.vertical, 4)
                .environment(\.transcriptPlaybackOwner, playback.controlsOwner(in: entries))
                .modifier(ChatTimeRevealGesture())
            }
            .scrollBounceBehavior(.basedOnSize)
            .modifier(ChatOvershootProbe()) // DEBUG UI tests only (#717).
            // Opens on the newest message and, as messages arrive, stream in or are trimmed from the top of the
            // capped log, keeps the bottom edge in place (#717). No scrollTo: an animated one aimed at geometry from
            // before a trim left the chat scrolled past its end, blank until scrolled by hand.
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("station.chat")
        // The entry's current text, so a reply still streaming in keeps growing in the sheet.
        .sheet(item: $selecting) { entry in
            SelectableTextSheet(text: Self.copyable(allEntries.first { $0.id == entry.id } ?? entry))
        }
    }

    /// The reply the player controls now, else the newest reply.
    private var controlledReplyID: String? {
        playback.presentationForControls?.id ?? entries.last {
            $0.speaker == .haili && !$0.notice && $0.updatePriority == nil
        }?.id
    }

    /// A host's refusal of one request (#608, #636): a system line, not a message. The store announces it once.
    private func notice(_ entry: ConversationEntry) -> some View {
        Label(entry.text, systemImage: "exclamationmark.bubble")
            .font(noticeFont)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityLabel("Not sent, \(ChatTimestamps.time(entry.date)). \(entry.text)")
    }

    @ViewBuilder
    private func bubble(_ entry: ConversationEntry) -> some View {
        let (isYou, segments) = (entry.speaker == .you, links.segments(for: entry))
        HStack {
            if isYou { Spacer(minLength: 48) }
            VStack(alignment: .leading, spacing: 8) {
                if entry.overheard || entry.notSent {
                    Text(entry.speaker == .you ? "You · not sent" : "\(entry.name ?? "Someone") · not sent")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true) // The bubble's own label says it.
                } else if let source = Self.placedSource(entry, thread: threadTargetID) {
                    // Every proactive card is attributed; addressed replies also name their session (#609, #636).
                    Label(source, systemImage: "arrow.turn.down.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true) // The bubble's own label says it.
                }
                messageContent(entry, segments: segments, isYou: isYou)
                replyDetails(entry)
                audioProblemNote(entry)
                if entry.speaker == .haili { replyActions(entry) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                (entry.overheard || entry.notSent) ? AnyShapeStyle(.quinary)
                    : isYou ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            // Copy, Share or select part of any message (#412).
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { StationPlatform.copy(Self.copyable(entry)) }
                ShareLink(item: Self.copyable(entry))
                Button("Select Text", systemImage: "selection.pin.in.out") { selecting = entry }
                pasteActions(entry)
                detailsActions(entry, segments: segments)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.timedLabel(entry, thread: threadTargetID))
            if !isYou { Spacer(minLength: 48) }
        }
    }

    @ViewBuilder private func replyActions(_ entry: ConversationEntry) -> some View {
        if entry.id == controlledReplyID {
            Label(playback.statusForControls, systemImage: "waveform.circle.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        TranscriptPlaybackActions(id: entry.id, playback: playback)
    }

    private func sharedControls(for owner: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Shared playback", systemImage: "waveform.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(playback.statusForControls).font(.caption).foregroundStyle(.secondary)
            TranscriptPlaybackActions(id: owner, playback: playback)
                .environment(\.transcriptPlaybackOwner, owner)
        }
    }
}

/// The whole message in a read-only text view, where any part of it can be selected and copied (#412).
private struct SelectableTextSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SelectableText(text: text)
                .padding()
                .navigationTitle("Select Text")
                .stationInlineTitle()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
