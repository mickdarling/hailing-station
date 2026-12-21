import HailCore
import SwiftUI

/// The voice dock (#1115) renders owner state and emits intents. The talk owner manages capture and sending.
/// The live caption adds height only during capture. At accessibility text sizes the controls stack.
struct VoiceDockView: View {
    @Environment(\.stationPalette) private var palette
    /// The connected station supplies its window's global player for the More menu.
    @Environment(ReplyPlaybackController.self) private var playback: ReplyPlaybackController?
    @Environment(\.stationDockActionIsCurrent) private var isCurrent
    @Environment(\.stationDockStopsMic) private var stopsMic
    let state: VoiceDockState
    /// The owner's live caption. It shows only while `state.showsCaption`.
    let caption: String?
    let onIntent: (VoiceDockIntent) -> Void
    var talkIdentifier = "station.voice-dock.talk"
    @Environment(\.horizontalSizeClass) private var widthClass
    private var wide: Bool {
        #if os(macOS)
        true
        #else
        widthClass == .regular
        #endif
    }
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledTarget: CGFloat = 44
    private var target: CGFloat { max(44, scaledTarget) }
    private var compactRow: Bool { !wide && !typeSize.isAccessibilitySize }

    var body: some View {
        VStack(spacing: 8) {
            if state.showsCaption {
                liveCaption
            }
            // Native bordered accessories can be taller than Talk. Keep both at the bottom inset in compact rows.
            let row = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8))
                : AnyLayout(HStackLayout(alignment: wide ? .center : .bottom, spacing: 8))
            row {
                primaryButton
                accessories
                    .fixedSize(horizontal: compactRow, vertical: false)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette[.elevatedSurface])
        .overlay(alignment: .top) { Divider().overlay(palette[.separator]) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("station.voice-dock")
    }

    private var liveCaption: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Live caption · not sent yet")
                .font(.caption)
                .foregroundStyle(palette[.textSecondary])
            Text(caption.flatMap { $0.isEmpty ? nil : $0 } ?? "Listening…")
                .font(.body)
                .foregroundStyle(palette[.textPrimary])
                .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                .truncationMode(.head)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("station.voice-dock.caption")
    }

    private var primaryButton: some View {
        Button {
            if let intent = state.primaryIntent { onIntent(intent) }
        } label: {
            ViewThatFits(in: .horizontal) {
                Label(state.label, systemImage: state.symbol)
                if compactRow {
                    Label(state.shortTitle, systemImage: state.symbol)
                    Text(state.shortTitle)
                        .font(.subheadline.bold())
                        .multilineTextAlignment(.center)
                        .lineLimit(2).minimumScaleFactor(0.65)
                }
            }
            .font(.headline)
            .labelStyle(.titleAndIcon)
            .frame(maxWidth: .infinity, minHeight: target)
        }
        .buttonStyle(StationTalkButtonStyle(recording: state.primary == .finish))
        .disabled(!state.isEnabled)
        .accessibilityLabel(state.label)
        .accessibilityValue(state.value)
        .accessibilityHint(state.hint)
        .accessibilityIdentifier(talkIdentifier)
    }

    /// Keep four equal targets in compact rows. At accessibility sizes stack full-width controls.
    private var accessories: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 6))
            : AnyLayout(HStackLayout(spacing: compactRow ? 4 : 6))
        return layout {
            if state.paste != .hidden {
                iconButton(.paste, symbol: "plus", intent: .paste, item: state.paste,
                           hint: "Opens pasted text for the next request.")
            }
            if state.escape != .hidden {
                iconButton(.interrupt, symbol: "xmark.octagon", intent: .escape, item: state.escape,
                           hint: "Discards any recording and sends Escape to the selected target.")
            }
            if state.privacy != .hidden {
                iconButton(stopsMic ? .stopMic : .privacy, symbol: stopsMic ? "mic.slash" : "lock",
                           intent: .privacy, item: state.privacy,
                           hint: stopsMic ? "Stops local capture. Mac privacy is not confirmed."
                               : "Requests a privacy change when available, or shows listening details.")
            }
            moreMenu
        }
        .controlSize(compactRow ? .mini : .regular)
    }

    private func iconButton(
        _ title: AccessoryTitle, symbol: String, intent: VoiceDockIntent, item: VoiceDockState.Item, hint: String
    ) -> some View {
        Button {
            guard intent != .escape || isCurrent() else { return }
            onIntent(intent)
        } label: {
            accessoryLabel(title, symbol: symbol)
        }
        .buttonStyle(.bordered)
        .disabled(item != .enabled)
        .accessibilityHint(hint)
        .accessibilityIdentifier("station.voice-dock.\(intent)")
    }

    private var moreMenu: some View {
        StationDockMoreMenu(playback: playback, onIntent: onIntent) {
            accessoryLabel(.more, symbol: "ellipsis")
        }
    }

    @ViewBuilder
    private func accessoryLabel(_ title: AccessoryTitle, symbol: String) -> some View {
        if typeSize.isAccessibilitySize {
            Label(title.rawValue, systemImage: symbol)
                .frame(maxWidth: .infinity, minHeight: target, alignment: .leading)
        } else if wide {
            Label(title.rawValue, systemImage: symbol)
                .frame(minHeight: target)
        } else {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.body).frame(height: 21)
                Text(title.compact).font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
            }
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title.rawValue)
            // The native border adds its own horizontal and vertical insets around this label.
            .frame(width: 40, height: 40)
        }
    }
}

private enum AccessoryTitle: String {
    case paste = "Paste"
    case interrupt = "Interrupt"
    case privacy = "Privacy"
    case stopMic = "Stop mic"
    case more = "More controls"

    var compact: String { self == .more ? "More" : rawValue }
}

#Preview("Voice dock · synthetic") {
    let label = DestinationLabel(hostName: "Studio", targetName: "build", targetKind: "tmux", targetID: "%1")
    let all = DockAccessories(escape: true, privacy: true, paste: true)
    let talks: [(TalkActivity, DestinationControlState)] = [
        (TalkActivity(phase: .idle, sendPending: false, interrupting: false), .confirmed(label)),
        (TalkActivity(phase: .recording, sendPending: false, interrupting: false), .confirmed(label)),
        (TalkActivity(phase: .idle, sendPending: true, interrupting: false), .confirmed(label)),
        (TalkActivity(phase: .idle, sendPending: false, interrupting: false), .confirming(saved: label)),
        (TalkActivity(phase: .recording, sendPending: false, interrupting: true), .confirmed(label))
    ]
    let states = talks.map { VoiceDockState.resolve(talk: $0.0, destination: $0.1, accessories: all) }
    ScrollView {
        VStack(spacing: 16) {
            ForEach(states.indices, id: \.self) { index in
                VoiceDockView(state: states[index], caption: "Also check what happens after the connection",
                              onIntent: { _ in })
            }
        }
    }
}
