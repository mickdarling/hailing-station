extension RailHost {
    /// Connection and handoff observations accompany the privacy observation used by the controls.
    @MainActor public init(
        store: HostConnectionStore, privacy: RailPrivacy?, availability: StationAvailability
    ) {
        let controller = store.ambientController
        let reconnect = controller?.reconnect
        var connection: RailConnection?
        if reconnect?.isPending == true {
            connection = .reconnecting
        } else if let notice = reconnect?.notice, notice.outcome != .applied {
            connection = .stopped(reason: notice.text)
        } else if let reason = controller?.stopReason {
            connection = .stopped(reason: reason)
        }
        self.init(privacy: privacy, handoff: controller?.handoff, availability: availability, connection: connection)
    }
}

/// A saved Off requires an explicit choice to enable Ambient before the Station rail can take over.
@MainActor
public struct StationConversationMove: Identifiable {
    private let binding: AmbientAudioBinding
    private let controller: AmbientListeningController
    public nonisolated var id: AmbientAudioBinding { binding }
    public let requiresEnable: Bool

    public init?(controller: AmbientListeningController?, binding: AmbientAudioBinding?) {
        guard let controller, let binding, controller.canStart(binding) else { return nil }
        self.controller = controller
        self.binding = binding
        requiresEnable = !controller.canMoveConversation(to: binding)
    }

    public func perform(in store: HostConnectionStore, at current: AmbientAudioBinding?, enabling: Bool) async {
        guard current == binding, store.ambientController === controller, enabling == requiresEnable,
              controller.canStart(binding) else { return }
        if enabling {
            await controller.turnOn(for: binding)
        } else {
            await controller.moveConversationHere(for: binding)
        }
    }
}
