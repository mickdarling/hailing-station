import HailCore
import SwiftUI

extension RootView {
    var redesignedStation: some View {
        StationScreen(hasDestination: destination != nil, needsRecovery: needsStationRecovery,
            header: { screenHeader }, listening: { phase, details in
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let privacy = stationPrivacy(at: tick.date)
                    stationRail(talk: phase, details: details, privacy: privacy)
                        .preference(key: StationDockPrivacyKey.self, value: privacy)
                }
            }, pane: { details, recovery, review in
                VStack(spacing: 0) {
                    if !details { mainAmbientSwitch }
                    stationRailNotices(details: details)
                    ambientListeningSurface.stationCollapsed(!details)
                    StationConversationPane(hasThread: chatThread != nil,
                        needsSetup: stationAvailability == .unconfigured,
                        playbackHeld: selectedPlaybackHeld,
                        chat: stationDocument.id(chatThread.map { [$0.hostID, $0.targetID] }),
                        fallback: { if destination == nil { conversationSurface } }, tools: { stationTools },
                        openDevices: openDevices, showsTools: details || destination == nil,
                        showsRecovery: recovery, reviewRecovery: review)
                }
            }, dock: { privacy, listening, routes in
                screenDock(privacy: privacy, showListening: listening, showRoutes: routes)
                    .environment(\.stationDockStopsMic, privacy?.localStop != nil)
            },
            routes: { dockRoutes }, recoveryState: recoveryState,
            inspectConnection: openDevices, chooseDestination: { showingDestinations = true })
            #if STATION_UI_FIXTURES
            .task(id: chatThread?.targetID) {
                if chatThread != nil { await seedChatIfRequested() }
            }
            #endif
            #if os(macOS)
            .stationBuildFooter()
            #endif
    }

    // The expanded card has its own switch. Keep its owner mounted when the compact switch is shown.
    @ViewBuilder private var mainAmbientSwitch: some View {
        if let binding = ambientDestinationBinding, destination != nil,
           let owner = connections.ambientController, owner.binding == nil || owner.binding == binding {
            Toggle("Ambient listening", isOn: Binding(get: { owner.ambientEnabled }, set: { enabled in
                if enabled { AmbientStopNotifier.requestAuthorization() }
                Task {
                    guard connections.ambientController === owner, ambientDestinationBinding == binding,
                          owner.binding == nil || owner.binding == binding else { return }
                    if enabled { await owner.turnOn(for: binding) } else { await owner.turnOff() }
                }
            }))
            .disabled(!owner.ambientEnabled && !owner.canStart(binding))
            .frame(minHeight: 44)
            .padding(.horizontal, 12)
            .accessibilityIdentifier("station.main.ambient")
        }
    }

    @ViewBuilder private var dockRoutes: some View {
        #if os(iOS)
        AudioRoutesSheetView(state: .resolve(diagnostics: audioRoutes.diagnostics, inputs: audioRoutes.inputs,
                             preferred: audioRoutes.preferredInput, selection: audioRoutes.selectionState,
                             hfp: nil)) { intent in
            Task {
                switch intent {
                case .selectInput(let id): _ = try? await audioRoutes.selectInput(id: id)
                case .retryInput: _ = try? await audioRoutes.retryInputSelection()
                case .setBluetoothHFP: break
                }
            }
        }
        #else
        audioSettingsOverview
        #endif
    }

    private func openDevices() { navigation.apply(.select(.devices)) }

    private var selectedPlaybackHeld: Bool {
        guard playback.isPaused, let reply = playback.presentationForControls, let destination else { return false }
        return replyPresentation(for: destination)?.id == reply.id
    }

    private var needsStationRecovery: Bool {
        if hasListeningRecovery { return true }
        switch stationAvailability {
        case .reconnecting, .offline, .failed, .selectionFailed: return true
        default: return false
        }
    }

    private var screenHeader: some View {
        HStack(spacing: 0) {
            StationScreenHeader(destination: screenDestination, availability: stationAvailability,
                                showingDestinations: $showingDestinations, browser: { destinationBrowser })
            if chatThread != nil || navigation.fullConversation {
                StationExpandToggle(expanded: Binding(get: { navigation.fullConversation }, set: { expanded in
                    if expanded != navigation.fullConversation { navigation.apply(.toggleFullConversation) }
                }))
                #if os(iOS)
                .accessibilityValue(navigation.fullConversation ? "Full screen" : "Standard view",
                                    isEnabled: StationPlatform.supportsWideLayout && horizontalSizeClass == .regular)
                #endif
                .padding(.trailing, 12)
            }
        }
    }

    @ViewBuilder
    private func screenDock(privacy: StationScreenPrivacy?, showListening: @escaping () -> Void,
                            showRoutes: @escaping () -> Void) -> some View {
        if let destination {
            let generation = connections.snapshots[destination.hostID]?.connectionGeneration
            let stillDisplayed: @MainActor @Sendable () -> Bool = {
                self.destination == destination && connections.snapshots[destination.hostID]?.connectionGeneration
                    == generation
            }
            stationTranscription(for: destination).renderingDock(StationDockControls(
                destination: { stillDisplayed() ? screenDestination : .none },
                privacy: privacy?.dockEnabled == true ? {
                    guard let privacy, stillDisplayed() else { return }
                    if privacy.localStop != nil || privacy.intent != nil {
                        activateStationPrivacy(privacy)
                    } else if stationPrivacy().privacy == .unsupported {
                        showListening()
                    }
                } : nil, listening: showListening, routes: showRoutes))
                .environment(playback)
                .environment(\.stationDockActionIsCurrent, stillDisplayed)
        } else {
            VoiceDockView(state: .resolve(talk: TalkActivity(phase: .idle, sendPending: false, interrupting: false),
                                          destination: screenDestination,
                                          accessories: DockAccessories(escape: false,
                                              privacy: privacy?.localStop != nil, paste: false)),
                          caption: nil) { intent in
                switch intent {
                case .privacy:
                    if let privacy, privacy.localStop != nil { activateStationPrivacy(privacy) }
                case .listeningControls: showListening()
                case .audioRoutes: showRoutes()
                default: break
                }
            }
        }
    }
}
