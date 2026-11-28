import HailCore
import SwiftUI

struct StationDockMoreMenu<Label: View>: View {
    let playback: ReplyPlaybackController?
    let escape: VoiceDockState.Item
    let onIntent: (VoiceDockIntent) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        #if os(iOS)
        label()
            .padding(.horizontal, 8)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            .accessibilityHidden(true)
            .overlay {
                StationDockMenuButton(playback: playback, escape: escape, onIntent: onIntent)
            }
        #else
        Menu {
            if let playback {
                Button("Replay", systemImage: "arrow.counterclockwise", action: playback.replayLatest)
                    .disabled(!playback.canReplayLatest)
                    .accessibilityIdentifier("station.voice-dock.replay")
                Button(playback.isMuted ? "Unmute" : "Mute",
                       systemImage: playback.isMuted ? "speaker.wave.2.fill" : "speaker.slash.fill",
                       action: playback.toggleMute)
                    .accessibilityIdentifier("station.voice-dock.mute")
                Divider()
            }
            Button("Audio routes", systemImage: "speaker.wave.2") { onIntent(.audioRoutes) }
                .accessibilityIdentifier("station.voice-dock.routes")
            Button("Listening controls", systemImage: "ear") { onIntent(.listeningControls) }
                .accessibilityIdentifier("station.voice-dock.listening")
            if escape != .hidden {
                Divider()
                Button("Interrupt", systemImage: "xmark.octagon", role: .destructive) { onIntent(.escape) }
                    .disabled(escape != .enabled)
                    .accessibilityHint("Discards any active recording and sends Escape immediately to the target.")
            }
        } label: {
            label()
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("station.voice-dock.more")
        #endif
    }
}

extension EnvironmentValues {
    @Entry var stationDockActionIsCurrent: @MainActor @Sendable () -> Bool = { true }
}

#if os(iOS)
/// UIKit supplies the actual end of the menu transition, including when Reduce Motion is on.
struct StationDockMenuButton: UIViewRepresentable {
    @Environment(\.stationDockActionIsCurrent) private var isCurrent
    let playback: ReplyPlaybackController?
    let escape: VoiceDockState.Item
    let onIntent: (VoiceDockIntent) -> Void

    func makeUIView(context: Context) -> DockMenuButton {
        let button = DockMenuButton()
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak button] completion in
            completion(button.map { $0.makeItems($0) } ?? [])
        }])
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = "More controls"
        button.accessibilityIdentifier = "station.voice-dock.more"
        return button
    }

    func updateUIView(_ button: DockMenuButton, context: Context) {
        let current = isCurrent
        button.makeItems = { menuItems($0, isCurrent: current) }
        button.canInterrupt = escape == .enabled
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DockMenuButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 44, height: 44))
    }

    private func menuItems(_ button: DockMenuButton, isCurrent: @escaping @MainActor () -> Bool) -> [UIAction] {
        var actions: [UIAction] = []
        if let playback {
            actions.append(button.item("Replay", "arrow.counterclockwise", "replay",
                                       attributes: playback.canReplayLatest ? [] : .disabled,
                                       perform: playback.replayLatest))
            let muted = playback.isMuted
            actions.append(button.item(muted ? "Unmute" : "Mute",
                                       muted ? "speaker.wave.2.fill" : "speaker.slash.fill", "mute") {
                if playback.isMuted == muted { playback.toggleMute() }
            })
        }
        actions.append(button.item("Audio routes", "speaker.wave.2", "routes") { onIntent(.audioRoutes) })
        actions.append(button.item("Listening controls", "ear", "listening") { onIntent(.listeningControls) })
        if escape != .hidden {
            let attributes: UIMenuElement.Attributes = escape == .enabled ? .destructive : [.disabled, .destructive]
            let interrupt = button.item("Interrupt", "xmark.octagon", "escape",
                                        attributes: attributes) { [weak button] in
                guard isCurrent(), button?.canInterrupt == true else { return }
                onIntent(.escape)
            }
            interrupt.accessibilityHint = "Discards any active recording and sends Escape immediately to the target."
            actions.append(interrupt)
        }
        return actions
    }
}

final class DockMenuButton: UIButton {
    var makeItems: (DockMenuButton) -> [UIAction] = { _ in [] }
    var canInterrupt = false
    private var presentingMenu = false
    private var pending: (() -> Void)?

    func item(_ title: String, _ symbol: String, _ id: String, attributes: UIMenuElement.Attributes = [],
              perform: @escaping () -> Void) -> UIAction {
        let action = UIAction(title: title, image: UIImage(systemName: symbol),
                              attributes: attributes) { [weak self] _ in
            guard let self, window != nil else { return }
            if presentingMenu { pending = perform } else { perform() }
        }
        action.accessibilityIdentifier = "station.voice-dock.\(id)"
        return action
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        presentingMenu = true
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         willEndFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        let finish = { [weak self] in
            guard let self else { return }
            presentingMenu = false
            let action = pending
            pending = nil
            if window != nil { action?() }
        }
        if let animator { animator.addCompletion(finish) } else { finish() }
    }
}
#endif
