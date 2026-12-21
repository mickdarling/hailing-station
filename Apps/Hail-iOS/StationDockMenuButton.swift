import HailCore
import SwiftUI

struct StationDockMoreMenu<Label: View>: View {
    let playback: ReplyPlaybackController?
    let onIntent: (VoiceDockIntent) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        #if os(iOS)
        // SwiftUI draws the same bordered control as its neighbors. UIKit owns taps and menu dismissal.
        Button(action: {}, label: label)
            .buttonStyle(.bordered)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay {
                StationDockMenuButton(playback: playback, onIntent: onIntent)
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
        } label: {
            label()
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("station.voice-dock.more")
        #endif
    }
}

extension EnvironmentValues {
    @Entry var stationDockStopsMic = false
    @Entry var stationDockActionIsCurrent: @MainActor @Sendable () -> Bool = { true }
}

#if os(iOS)
/// UIKit supplies the actual end of the menu transition, including when Reduce Motion is on.
struct StationDockMenuButton: UIViewRepresentable {
    let playback: ReplyPlaybackController?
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
        button.makeItems = { menuItems($0) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DockMenuButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 44, height: 44))
    }

    private func menuItems(_ button: DockMenuButton) -> [UIAction] {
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
        return actions
    }
}

final class DockMenuButton: UIButton {
    var makeItems: (DockMenuButton) -> [UIAction] = { _ in [] }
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
