import HailCore
import SwiftUI

extension RootView {
    private var listeningPhase: StationMenuStatus.Listening {
        connections.ambientController.map(StationMenuListeningPublisher.phase) ?? .off
    }

    // A newly selected host cannot describe or change another stream still draining.
    private var listeningAtDestination: Bool {
        guard let active = connections.ambientController?.binding else { return false }
        return active == ambientDestinationBinding && listeningPhase == .listening
    }

    func stationPrivacy(at date: Date = .now) -> StationScreenPrivacy {
        StationScreenPrivacy(displayedHost: destination?.hostID, binding: ambientDestinationBinding,
                             liveBinding: connections.ambientController?.binding,
                             settings: privacySettingsState(now: date))
    }

    func activateStationPrivacy(_ shown: StationScreenPrivacy) {
        guard let intent = shown.intent, case .privacy(_, let host, let generation) = intent else { return }
        performPrivacySettings(intent) {
            destination?.hostID == host && connections.snapshots[host]?.connectionGeneration == generation
                && stationPrivacy() == shown
        }
    }

    func stationRail(talk: TalkCapturePhase?, details: Binding<Bool>, privacy: StationScreenPrivacy) -> some View {
        let host = RailHost(store: connections, privacy: privacy.privacy, availability: stationAvailability)
        let rail = StationListeningRail(listening: listeningPhase, talk: talk, host: host)
        let binding = destination == nil ? nil : ambientDestinationBinding
        let controller = connections.ambientController
        let canMove = binding.map { controller?.canMoveConversation(to: $0) == true } == true
        return StationCaptureRail(rail: rail, ambientEngine: echoGuard.ambientInputEngineState,
                                  listeningDevice: rail.capture == .ambient ? localDeviceTitle : nil,
                                  details: details, privacy: privacy, canMove: canMove, move: {
            guard let controller, let binding, canMove else { return }
            Task {
                guard scenePhase == .active, destination != nil, ambientDestinationBinding == binding,
                      connections.ambientController === controller else { return }
                await controller.moveConversationHere(for: binding)
            }
        }, activatePrivacy: { activateStationPrivacy(privacy) })
        .padding(.horizontal, 8)
    }

    func stationRailNotices(details: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let handoff = connections.ambientController?.handoff, case .movedAway = handoff {
                if !details {
                    Label("Ambient armed · \(handoff.status)", systemImage: "ear")
                        .font(.callout)
                        .accessibilityIdentifier("station.rail.armed")
                }
            } else if let controller = connections.ambientController, !controller.isOn,
                      let reason = controller.stopReason {
                Label(reason, systemImage: "ear")
                    .font(.callout)
                    .accessibilityLabel("Ambient listening. \(reason)")
                    .accessibilityIdentifier("station.rail.listening-stop")
            }
            if let failure = privacySettingsRequest.failure { Text(failure).font(.callout) }
            if listeningAtDestination, let id = destination?.hostID, let media = connections.mediaMode[id] {
                MediaModeStatusView(status: media)
            }
        }
        .padding(.horizontal, 12)
    }

    private var localDeviceTitle: String {
        switch StationRedesignLaunch.idiom {
        case .mac: "Mac"
        case .pad: "iPad"
        case .phone: "iPhone"
        }
    }

    var hasListeningRecovery: Bool {
        let reconnect = connections.ambientController?.reconnect
        return reconnect?.isPending == true || reconnect?.notice.map { $0.outcome != .applied } == true
    }

    func recoveryState(at date: Date, turn: TurnOutcome?) -> RecoverySheetState {
        .resolve(availability: stationAvailability, destination: screenDestination,
                 privacy: stationPrivacy(at: date).privacy,
                 listening: (listeningPhase, hasListeningRecovery || listeningPhase.isOn), turn: turn)
    }
}

/// Read only the installed window's Talk resources, and only while its dock reports a recording.
private struct StationCaptureRail: View {
    let rail: StationListeningRail
    let ambientEngine: MicEngineState
    let listeningDevice: String?
    @Binding var details: Bool
    let privacy: StationScreenPrivacy
    let canMove: Bool
    let move: () -> Void
    let activatePrivacy: () -> Void
    @StationTranscriptionView.WindowTalk var talkSession

    private var engine: MicEngineState {
        switch rail.capture {
        case .inactive: return .unknown
        case .ambient: return ambientEngine
        case .talk:
            guard let owner = talkSession.owner, CapturePlaybackSuppression.liveness[owner]?() == true,
                  let input = talkSession.resources.capture as? AVAudioEngineCapture else { return .unknown }
            return input.inputEngineState
        }
    }

    var body: some View {
        let (state, style) = rail.presentation(engine: engine)
        StationListeningControls(state: state, barStyle: style, listeningDevice: listeningDevice,
                                 details: $details, canMove: canMove, move: move, privacyTitle: privacy.title,
                                 canChangePrivacy: privacy.intent != nil, activatePrivacy: activatePrivacy)
            .preference(key: StationRailDetailKey.self, value: state.detail)
    }
}

/// The two action slots depend only on available width and text size, never the device holding the stream.
struct StationListeningControls: View {
    let state: ListeningPrivacyRailState
    let barStyle: ListeningBarStyle
    let listeningDevice: String?
    @Binding var details: Bool
    let canMove: Bool
    let move: () -> Void
    let privacyTitle: String
    let canChangePrivacy: Bool
    let activatePrivacy: () -> Void
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44

    var body: some View {
        GeometryReader { space in
            let wide = space.size.width >= 540
            HStack(spacing: 4) {
                ListeningPrivacyRailView(state: state, isDetailPresented: $details,
                                         listeningDevice: listeningDevice, barStyle: barStyle)
                Button(action: move) {
                    action(AmbientHandoff.listenHereTitle, icon: "arrow.down.left.circle",
                           width: wide ? 196 : min(172, space.size.width * 0.42))
                        .background(.tint.opacity(canMove ? 0.14 : 0.05), in: Capsule())
                }
                .disabled(!canMove)
                .accessibilityLabel(AmbientHandoff.listenHereTitle)
                .accessibilityHint("Moves ambient listening and replies to this device")
                .accessibilityIdentifier("station.ambient-listen-here")
                Button(action: activatePrivacy) {
                    action(privacyTitle, icon: privacyTitle == "Go private" ? "lock" : "lock.open",
                           width: wide ? 144 : 44)
                }
                .disabled(!canChangePrivacy)
                .accessibilityLabel(privacyTitle)
                .accessibilityIdentifier("station.rail.privacy")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
        }
        .frame(height: max(44, rowHeight))
    }

    private func action(_ title: String, icon: String, width: CGFloat) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(title).font(.subheadline.weight(.semibold)).fixedSize()
            Text(title).font(.footnote.weight(.semibold)).fixedSize()
            Text(title).font(.caption.weight(.semibold)).fixedSize()
            if title == AmbientHandoff.listenHereTitle {
                Text("Move here").font(.footnote.weight(.semibold)).fixedSize()
            }
            Image(systemName: icon).font(.body.weight(.semibold)).dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
        .padding(.horizontal, 4)
        .frame(width: max(44, width), height: max(44, rowHeight))
        .contentShape(Rectangle())
        .help(title)
    }
}
