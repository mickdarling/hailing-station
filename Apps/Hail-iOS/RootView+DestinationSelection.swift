// swiftlint:disable file_length
import Foundation
import HailCore
import HailProtocol

extension StationDestinationOwner {
    func openSession(_ option: Destination, confirmedWarning: SessionSwitchWarning? = nil,
                     manualTalkActive: Bool = false) async -> SessionOpenResult {
        guard scenePhase == .active, let current = availableDestinations.first(where: {
            $0.hostID == option.hostID && $0.target.id == option.target.id
        }) else { return .unavailable }
        let talkDestination = TalkDestinationID(endpointID: current.hostID, targetID: current.target.id)
        if destination == current, connections.talkBinding(for: talkDestination) != nil { return .opened }
        let ambientOn = connections.ambientController?.isOn == true
        if let warning = SessionSwitchWarning(ambient: ambientOn, talk: manualTalkActive),
           confirmedWarning != warning, confirmedWarning != .ambientAndTalk {
            return .needsConfirmation(warning)
        }
        await select(current)
        guard scenePhase == .active, let selected = destination,
              selected.hostID == current.hostID, selected.target.id == current.target.id else { return .unavailable }
        return .opened
    }

    var destination: Destination? {
        guard let authorizedConnectionGeneration = ambientRestoreAuthorization.authorizedGeneration(
            hostID: selectedHostID, targetID: selectedTargetID,
            foregroundAuthorized: selectionAuthorizedForReadyConnection, generation: authorizedConnectionGeneration
        ),
              let selectedHostID, let selectedTargetID, let rememberedSelection else { return nil }
        return availableDestinations.first {
            $0.hostID == selectedHostID && $0.target.id == selectedTargetID
                && connections.snapshots[$0.hostID]?.connectionGeneration == authorizedConnectionGeneration
                && ambientRestoreAuthorization.matches(rememberedSelection, endpoint: $0.endpoint, target: $0.target)
        }
    }

    /// Device activity only belongs to the session whose current transport binding owns it.
    var confirmedListeningActivity: ListeningSettingsState.Activity? {
        guard let binding = ambientDestinationBinding, let controller = connections.ambientController,
              controller.binding == binding else { return nil }
        return ListeningSettingsState(controller: controller).activity
    }

    /// Only core's applied, still-current binding may advance authorization without a foreground selection.
    private var appliedAmbientBinding: AmbientAudioBinding? {
        ambientRestoreAuthorization.appliedBinding(hostID: selectedHostID, targetID: selectedTargetID)
    }

    private var ambientRestoreAuthorization: AmbientRestorePresentation {
        let binding = selectedHostID.flatMap { host in
            selectedTargetID.flatMap { connections.ambientBinding(host: host, targetID: $0) }
        }
        return AmbientRestorePresentation(controller: connections.ambientController, confirmedBinding: binding)
    }

    @MainActor
    func acceptAppliedAmbientRestore() -> Bool {
        guard let binding = appliedAmbientBinding else { return false }
        if let selection = rememberedSelection, let host = connections.snapshots[binding.hostID],
           let target = host.targets.first(where: { $0.id == binding.targetID }),
           let refreshed = ambientRestoreAuthorization.restoredSelection(selection, endpoint: host.endpoint,
                                                                         target: target) {
            rememberedSelection = refreshed
            if refreshed != selection {
                let revision = selectionRevision
                Task {
                    guard selectionRevision == revision, rememberedSelection == refreshed else { return }
                    await selectionStore.save(refreshed)
                }
            }
        }
        selectionAuthorizedForReadyConnection = true
        authorizedConnectionGeneration = binding.connectionGeneration
        return true
    }

    @MainActor
    func performAmbientNoticeAction(_ action: AmbientRestorePresentation.NoticeAction) {
        switch action {
        case .selectDestination: showingDestinations = true
        case .resume(let binding): Task { await connections.ambientController?.turnOn(for: binding) }
        }
    }

    @MainActor
    func select(_ option: Destination) async {
        guard scenePhase == .active else { return }
        selectionRevision &+= 1
        let revision = selectionRevision
        let phaseRevision = scenePhaseRevision
        guard let connectionGeneration = connections.snapshots[option.hostID]?.connectionGeneration else {
            return
        }
        do {
            try await connections.selectTarget(host: option.hostID, targetID: option.target.id)
            guard scenePhase == .active,
                  scenePhaseRevision == phaseRevision,
                  selectionRevision == revision else { return }
            guard let current = connections.snapshots[option.hostID],
                  current.state == .ready,
                  current.connectionGeneration == connectionGeneration else { return }
            selectedHostID = option.hostID
            selectedTargetID = option.target.id
            let selection = DestinationSelection(
                hostID: option.hostID,
                hostURL: option.endpoint.url.absoluteString,
                targetID: option.target.id,
                targetName: option.target.name
            )
            rememberedSelection = selection
            selectionAuthorizedForReadyConnection = true
            authorizedConnectionGeneration = connectionGeneration
            await selectionStore.save(selection)
        } catch {
            guard selectionRevision == revision else { return }
            await forgetSelection(preservingRestore: false)
        }
    }

    @MainActor
    func restoreSelectionOnce() async {
        guard !didRestoreSelection else { return }
        didRestoreSelection = true
        rememberedSelection = await selectionStore.load()
        await reconcileRememberedSelection()
    }

    @MainActor
    func reconcileRememberedSelection() async {
        if acceptAppliedAmbientRestore() { return }
        // Core confirms a pending transport restore even in the background; do not race its selection round trip.
        guard connections.ambientController?.reconnect.isPending != true else { return }
        guard scenePhase == .active,
              didRestoreSelection,
              !isRestoringSelection,
              let rememberedSelection else { return }
        guard let host = connections.hosts.first(where: {
            rememberedSelection.matches(endpoint: $0.endpoint)
        }) else {
            if didRestoreHosts { await forgetSelection() }
            return
        }
        guard host.state == .ready else {
            selectionAuthorizedForReadyConnection = false
            authorizedConnectionGeneration = nil
            return
        }
        guard host.receivedTargetList else { return }
        guard let target = host.targets.first(where: {
            rememberedSelection.matches(endpoint: host.endpoint, target: $0)
        }) else {
            await forgetSelection()
            return
        }
        if selectionAuthorizedForReadyConnection,
           authorizedConnectionGeneration == host.connectionGeneration { return }
        selectionAuthorizedForReadyConnection = false
        authorizedConnectionGeneration = nil

        await authorizeRememberedSelection(rememberedSelection, host: host, target: target)
    }
}

extension StationDestinationOwner {
    @MainActor
    private func authorizeRememberedSelection(
        _ rememberedSelection: DestinationSelection,
        host: HostConnectionSnapshot,
        target: TargetInfo
    ) async {
        isRestoringSelection = true
        let revision = selectionRevision
        let phaseRevision = scenePhaseRevision
        let connectionGeneration = host.connectionGeneration
        do {
            try await connections.selectTarget(host: host.id, targetID: target.id, restoring: true)
        } catch {
            authorizationFailed(
                revision: revision,
                phaseRevision: phaseRevision,
                hostID: host.id,
                connectionGeneration: connectionGeneration
            )
            return
        }
        isRestoringSelection = false
        guard scenePhase == .active,
              scenePhaseRevision == phaseRevision,
              selectionRevision == revision,
              self.rememberedSelection == rememberedSelection else {
            retryReconciliationIfActive()
            return
        }
        guard let current = connections.hosts.first(where: { $0.id == host.id }),
              current.state == .ready,
              current.connectionGeneration == connectionGeneration,
              current.targets.contains(where: {
                  rememberedSelection.matches(endpoint: current.endpoint, target: $0)
              }) else {
            selectionAuthorizedForReadyConnection = false
            authorizedConnectionGeneration = nil
            Task { await reconcileRememberedSelection() }
            return
        }
        selectedHostID = host.id
        selectedTargetID = target.id
        selectionAuthorizedForReadyConnection = true
        authorizedConnectionGeneration = connectionGeneration
    }

    @MainActor
    private func authorizationFailed(
        revision: UInt,
        phaseRevision: UInt,
        hostID: HostEndpoint.Identifier,
        connectionGeneration: UUID
    ) {
        isRestoringSelection = false
        guard scenePhase == .active,
              scenePhaseRevision == phaseRevision,
              selectionRevision == revision else {
            retryReconciliationIfActive()
            return
        }
        selectedHostID = nil
        selectedTargetID = nil
        selectionAuthorizedForReadyConnection = false
        authorizedConnectionGeneration = nil
        if connections.snapshots[hostID]?.connectionGeneration != connectionGeneration {
            retryReconciliationIfActive()
        }
    }

    @MainActor
    private func retryReconciliationIfActive() {
        guard scenePhase == .active else { return }
        Task { await reconcileRememberedSelection() }
    }

    @MainActor
    private func retainAmbientSelectionForPersistence() -> Bool {
        if acceptAppliedAmbientRestore() { return true }
        guard let selection = rememberedSelection,
              selectedHostID == selection.hostID, selectedTargetID == selection.targetID,
              let host = connections.snapshots[selection.hostID],
              ambientRestoreAuthorization.retainsSelection(selection, endpoint: host.endpoint) else { return false }
        selectionAuthorizedForReadyConnection = false
        authorizedConnectionGeneration = nil
        return true
    }

    @MainActor
    func forgetSelection(preservingRestore: Bool = true) async {
        if preservingRestore, retainAmbientSelectionForPersistence() { return }
        selectionRevision &+= 1
        selectedHostID = nil
        selectedTargetID = nil
        rememberedSelection = nil
        selectionAuthorizedForReadyConnection = false
        authorizedConnectionGeneration = nil
        await selectionStore.save(nil)
    }
}

enum SessionSwitchWarning: Equatable {
    case ambient, talk, ambientAndTalk

    init?(ambient: Bool, talk: Bool) {
        switch (ambient, talk) {
        case (true, true): self = .ambientAndTalk
        case (true, false): self = .ambient
        case (false, true): self = .talk
        case (false, false): return nil
        }
    }

    var message: String {
        let ambient = "Ambient listening may stop, along with a reply it is playing."
        let talk = "Finish the Talk recording before switching if you want to send it."
        switch self {
        case .ambient: return ambient
        case .talk: return talk
        case .ambientAndTalk: return ambient + " " + talk
        }
    }
}
