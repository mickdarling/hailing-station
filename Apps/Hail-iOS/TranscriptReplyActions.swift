import HailCore
import SwiftUI

struct TranscriptReplyActions: View {
    let id: String
    let copy: () -> Void
    let details: () -> Void
    @Environment(ReplyPlaybackController.self) private var playback: ReplyPlaybackController?
    @Environment(\.stationPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let playback {
                TranscriptPlaybackActions(id: id, playback: playback)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { documentButtons }.fixedSize()
                VStack(alignment: .leading, spacing: 0) { documentButtons }
            }
            .font(.caption)
            .foregroundStyle(palette[.textSecondary])
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var documentButtons: some View {
        Button(action: copy) {
            Label("Copy", systemImage: "doc.on.doc").transcriptTarget()
        }
        .accessibilityIdentifier("station.transcript.copy")
        Button(action: details) {
            HStack(spacing: 5) {
                Text("Delivery details").fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right")
            }
            .transcriptTarget()
        }
        .accessibilityIdentifier("station.transcript.details")
    }
}

extension EnvironmentValues {
    @Entry var transcriptPlaybackOwner: String?
}

/// Bind the actions to the row's identity, even while a newer answer is arriving.
struct TranscriptPlaybackActions: View {
    let id: String
    let playback: ReplyPlaybackController
    var offersReplay = true
    @Environment(\.transcriptPlaybackOwner) private var visibleOwner

    private var owner: Bool { visibleOwner.map { $0 == id } ?? playback.ownsPlayback(for: id) }

    var body: some View {
        let retained = offersReplay && playback.hasReplay(for: id)
        if owner || retained {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { buttons(owner: owner, retained: retained) }.fixedSize()
                VStack(alignment: .leading, spacing: 0) { buttons(owner: owner, retained: retained) }
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            if retained, playback.replayFailed(for: id) {
                Label("Replay failed", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .accessibilityIdentifier("station.transcript.replayFailed")
            }
        }
    }

    @ViewBuilder private func buttons(owner: Bool, retained: Bool) -> some View {
        let presentedOwner = playback.playbackOwnerID
        if owner {
            Button {
                if playback.playbackOwnerID == presentedOwner { playback.togglePause() }
            } label: {
                Label(playback.isPaused ? "Resume" : "Pause",
                      systemImage: playback.isPaused ? "play.fill" : "pause.fill")
                    .transcriptTarget()
            }
            .accessibilityIdentifier("station.transcript.pause")
        }
        if retained {
            Button {
                playback.replay(for: id)
            } label: {
                Label("Replay", systemImage: "arrow.counterclockwise").transcriptTarget()
            }
            .disabled(!playback.canReplay(for: id))
            .accessibilityIdentifier("station.transcript.replay")
        }
        if owner {
            Button {
                if playback.playbackOwnerID == presentedOwner { playback.toggleMute() }
            } label: {
                Label(playback.isMuted ? "Unmute" : "Mute",
                      systemImage: playback.isMuted ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .transcriptTarget()
            }
            .accessibilityIdentifier("station.transcript.mute")
        }
    }
}

private extension View {
    func transcriptTarget() -> some View {
        frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
    }
}
