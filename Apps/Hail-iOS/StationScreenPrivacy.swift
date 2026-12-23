import Foundation
import HailCore
import HailProtocol
import SwiftUI

/// A saved Off requires an explicit choice to enable Ambient. It doesn't make the rail a dead end.
@MainActor
struct StationConversationMove: Identifiable {
    let binding: AmbientAudioBinding
    nonisolated var id: AmbientAudioBinding { binding }
    private let controller: AmbientListeningController
    let requiresEnable: Bool

    init?(controller: AmbientListeningController?, binding: AmbientAudioBinding?) {
        guard let controller, let binding, controller.canStart(binding) else { return nil }
        self.controller = controller
        self.binding = binding
        requiresEnable = !controller.canMoveConversation(to: binding)
    }

    func perform(in store: HostConnectionStore, at current: AmbientAudioBinding?, enabling: Bool) async {
        guard current == binding, store.ambientController === controller, enabling == requiresEnable,
              controller.canStart(binding) else { return }
        if enabling {
            await controller.turnOn(for: binding)
        } else {
            await controller.moveConversationHere(for: binding)
        }
    }

    func confirmation(enable: @escaping () -> Void) -> Alert {
        Alert(title: Text("Turn on Ambient listening here?"),
              message: Text("This device will use its microphone and play replies."),
              primaryButton: .default(Text("Turn on and move"), action: enable),
              secondaryButton: .cancel())
    }
}

/// The rail and dock use the same displayed switch, including the stopped-listening exception.
struct StationScreenPrivacy: Equatable {
    let privacy: RailPrivacy?
    let intent: PrivacySettingsIntent?
    let binding: AmbientAudioBinding?
    let live: AmbientAudioBinding?
    let localStop: AmbientAudioBinding?

    /// A change of presentation (e.g. unconfirmed to Off) must not swallow an On tap.
    /// Never reinterpret a stale tap as the opposite command or apply it to another selection.
    func accepts(_ shown: Self) -> Bool {
        intent != nil && intent == shown.intent && binding == shown.binding
    }

    var label: StationPrivacyLabel {
        guard case .status(let status) = privacy else { return .unavailable }
        if status.pending { return .waiting }
        if status.isPrivate { return .on }
        guard intent != nil else { return .unavailable }
        return status.shown == .confirmedNotPrivate ? .off : .unknown
    }

    var title: String {
        if case .status(let status) = privacy, status.isPrivate { return "Leave private mode" }
        return "Go private"
    }

    var dockEnabled: Bool { localStop != nil || intent != nil || privacy == .unsupported }

    init(displayedHost: HostEndpoint.Identifier?, binding: AmbientAudioBinding?, liveBinding: AmbientAudioBinding?,
         settings: PrivacySettingsState, reconnecting: AmbientAudioBinding? = nil) {
        self.binding = binding
        live = liveBinding
        localStop = reconnecting
        guard let host = settings.host, host.id == displayedHost, host.state == .ready,
              liveBinding == nil || (liveBinding == binding && liveBinding?.hostID == host.id
                                     && liveBinding?.connectionGeneration == host.connectionGeneration),
              !settings.isListeningToHost || liveBinding != nil else {
            (privacy, intent) = (nil, nil)
            return
        }
        guard host.capabilities.contains(DuckMode.privacySwitchCapability) else {
            (privacy, intent) = (.unsupported, nil)
            return
        }
        privacy = .status(settings.privacy)
        intent = settings.canRequestPrivacy && !settings.privacy.pending
            ? .privacy(!settings.privacy.isPrivate, host: host.id, generation: host.connectionGeneration) : nil
    }
}

enum StationPrivacyLabel: String {
    case on = "Privacy on"
    case off = "Privacy off"
    case unknown = "Go private"
    case waiting = "Privacy pending"
    case unavailable = "Privacy N/A"
    case stop = "Stop mic"

    var icon: String {
        switch self {
        case .on: "lock.fill"
        case .off: "lock.open"
        case .unknown: "lock"
        case .waiting: "clock"
        case .unavailable: "lock.slash"
        case .stop: "mic.slash"
        }
    }
}

/// Leave room for both the microphone indicator and the status symbol, even at SE width.
struct StationRailLayout {
    let move: CGFloat
    let privacy: CGFloat
    static let spacing: CGFloat = 8

    init(width: CGFloat, accessibility: Bool) {
        let available = width - 2 * Self.spacing
        privacy = accessibility ? width : max(44, min(158, available - 120, width * 0.44))
        move = max(44, min(196, available - 76 - (accessibility ? 0 : privacy), width * 0.29))
    }
}

struct StationPrivacyButton: View {
    let label: StationPrivacyLabel
    let width: CGFloat
    let height: CGFloat
    let activate: () -> Void

    var body: some View {
        let enabled = label != .waiting && label != .unavailable
        let color: Color = enabled ? (label == .on ? .green : .accentColor) : .secondary
        Button(action: activate) {
            ViewThatFits(in: .horizontal) {
                Label(label.rawValue, systemImage: label.icon).font(.subheadline.bold()).fixedSize()
                Text(label.rawValue).font(.footnote.bold()).fixedSize()
                Text(label.rawValue).font(.caption.bold()).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(enabled ? Color.primary : .secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 6)
            .frame(width: width, height: height)
            .background(color.opacity(label == .on ? 0.32 : 0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(color, lineWidth: label == .on ? 2 : 1))
            .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel(label == .stop ? "Stop this microphone" : "Privacy")
        .accessibilityValue(label.rawValue)
        .accessibilityHint(hint)
        .accessibilityIdentifier("station.rail.privacy")
    }

    private var hint: String {
        switch label {
        case .waiting: "Waiting for the Mac to confirm."
        case .unavailable: "Privacy requires a connected Mac that supports it."
        case .on: "Leave private mode"
        case .off, .unknown: "Go private"
        case .stop: "Stops local capture. Mac privacy is not confirmed."
        }
    }
}
