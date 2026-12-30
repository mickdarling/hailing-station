// swiftlint:disable file_length
import AVFAudio
import HailCore
import Speech
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
import HailProtocol
#endif

// SwiftPM's native lifecycle adapter compiles the real card, with peripheral panels supplied by its fixture.
#if !SWIFT_PACKAGE
extension View {
    func stationCard(minHeight: CGFloat = 320) -> some View {
        frame(maxWidth: .infinity, minHeight: minHeight)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

struct CaptureSafeLabsView: View {
    let audioSession: any AudioSessionDiagnosticsProviding
    let playback: ReplyPlaybackController

    var body: some View {
        List {
            NavigationLink("Live transcription") {
                if #available(iOS 26.0, *) {
                    TranscriptionLabView(
                        audioSession: audioSession,
                        globalReplyAudioSpeaking: playback.isReplyAudioOutputBusy,
                        controlledReplyPlaybackStatus: playback.statusForControls,
                        replyFailureStatuses: playback.terminalReplyFailureStatuses,
                        onCaptureWillBegin: { CapturePlaybackSuppression.begin($0, using: playback) },
                        onCaptureDidEnd: {
                            CapturePlaybackSuppression.end($0, using: playback, resuming: $1)
                        },
                        onCaptureTeardownCompleted: {
                            CapturePlaybackSuppression.markCleanupComplete($0, using: playback)
                        }
                    )
                }
            }
            #if os(iOS)
            NavigationLink("Routing spike") { RoutingSpikeView() }
            #endif
            StationRedesignLabsSection()
        }
        .navigationTitle("Labs")
        .stationToolBackNavigation()
    }
}

extension TranscriptionLabView {
    @MainActor
    func prepareCaptureAuthorization() async -> Bool {
        talkStatus = .message("Requesting microphone and speech access…")
        guard await requestHailPermissions() else {
            talkStatus = .message("Microphone and speech recognition permissions are required.")
            releaseCaptureExclusivityAfterWork()
            return false
        }
        return true
    }

    @MainActor
    func prepareForcedFinish() async -> Bool {
        let pendingStart = startTask
        pendingStart?.cancel()
        await deactivateTalkRoute()
        await pendingStart?.value
        guard let pendingInterrupt = interruptTask else { return false }
        await pendingInterrupt.value
        return true
    }

    @MainActor
    func restorePlaybackAfterFinish() {
        if scenePhase == .active {
            isForcedTeardown = false
            endCaptureExclusivity(resumingPlayback: true)
        } else {
            onCaptureTeardownCompleted?(captureOwnerID)
            restorePlaybackIfRequestedAndReady()
        }
    }

    func markAudioReceived() {
        guard !hasReceivedAudio else { return }
        hasReceivedAudio = true
        talkStatus = .message("Receiving audio")
    }

    @MainActor
    func noteDestinationChange(
        previous: ConversationDestinationID?, current: ConversationDestinationID?
    ) {
        guard current != previous else { return }
        destinationGeneration = UUID()
        let invalidatedSend = pendingSendID != nil
        if let pendingDestinationID { Self.uncorrelatedDestinations.insert(pendingDestinationID) }
        clearPendingSend()
        guard talkStatus != .destinationChanged else { return }
        if invalidatedSend || (!isStarting && !isRecording && !isFinalizing && !isInterrupting) {
            talkStatus = .ready
        }
    }

    func receiveResult(_ result: TranscriptionResult) {
        guard result.utteranceID == activeUtteranceID else { return }
        if result.isFinal {
            appendFinal(result.text)
            volatileText = ""
        } else {
            volatileText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func appendFinal(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        finalText = [finalText, trimmed].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// TCC invokes these callbacks on arbitrary queues, so this bridge must not inherit the view's MainActor.
private func requestHailPermissions() async -> Bool {
    let microphone = await StationPlatform.requestMicrophone()
    guard microphone else { return false }

    return await withCheckedContinuation(isolation: nil) { continuation in
        SFSpeechRecognizer.requestAuthorization { @Sendable status in
            continuation.resume(returning: status == .authorized)
        }
    }
}

extension RootView {
    var hasReadyHost: Bool {
        connections.hosts.contains(where: { $0.state == .ready })
    }

    /// Tap-to-talk capture state for the diagnostics log (#234); nothing is recorded while logging is off.
    func tapToTalk(started: Bool) {
        diagnostics.record(.captureState, [.state: .token(started ? "tap_to_talk_start" : "tap_to_talk_end")])
    }

    /// A heal dropped `count` capture holds with no live capture behind them (#760): logged as a tap-to-talk end with
    /// reason `other` and the count, from the existing vocabulary, so older Macs still accept the batch.
    /// Static, taking the diagnostics weakly from its caller, so a reporter never keeps a closed scene alive (#763).
    static func logHeal(_ count: Int, to diagnostics: DeviceDiagnostics?) {
        guard count > 0, let diagnostics else { return }
        diagnostics.record(.captureState, [
            .state: .token("tap_to_talk_end"), .reason: .token("other"), .count: .integer(Int64(count))
        ])
    }
}
#endif

extension StationRootView {
    /// Ambient listening (#203) appears only for a confirmed destination whose host advertises `stream_audio`.
    @ViewBuilder
    var ambientListeningSurface: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let (binding, hostName) = ambientPresentation {
                AmbientListeningCard(connections: connections, reconcileDestination: reconcileAmbientDestination,
                    content: AmbientListeningCardContent(
                        binding: binding, hostName: hostName,
                        connections: connections, audioSession: audioRoutes, playback: playback,
                        echoGuard: echoGuard, diagnostics: diagnostics
                    ))
            }
            if ambientPresentation == nil, let reason = connections.ambientController?.stopReason {
                Text(reason).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("station.ambient-stop-reason")
            }
            reconnectNotice
        }
        .onChange(of: connections.ambientController?.reconnect.notice) { _, _ in
            // Accept core's same-destination generation in background as well as foreground.
            if acceptAppliedAmbientRestore() { return }
            Task { await reconcileRememberedSelection() }
        }
    }

    private var ambientPresentation: (AmbientAudioBinding, String)? {
        ambientRestorePresentation.card(hostName: destination?.endpoint.name)
    }

    private var ambientRestorePresentation: AmbientRestorePresentation {
        let binding = destination.flatMap { connections.ambientBinding(host: $0.hostID, targetID: $0.target.id) }
        return AmbientRestorePresentation(controller: connections.ambientController, confirmedBinding: binding)
    }

    /// A reconnect outcome belongs to the root surface. It never retains a card, capture, or destination binding.
    @ViewBuilder
    private var reconnectNotice: some View {
        if let notice = ambientRestorePresentation.notice {
            VStack(alignment: .leading, spacing: 6) {
                Text(notice.text)
                if let action = ambientRestorePresentation.noticeAction {
                    Button(action.title) { performAmbientNoticeAction(action) }
                    .buttonStyle(.borderedProminent)
                }
            }
            .accessibilityIdentifier("station.ambient-reconnect-notice")
        }
    }
}

/// The shipped card's native disappearance forwards to the destination owner, not an owner stop.
struct AmbientListeningCard<Content: View>: View {
    let connections: HostConnectionStore
    let reconcileDestination: @MainActor () async -> Void
    let content: Content

    var controller: AmbientListeningController? { connections.ambientController }

    var body: some View {
        content.onDisappear { Task { await reconcileDestination() } }
    }
}

/// Station remembers the toggle locally. It starts only in the foreground, keeps capture alive through the background
/// and guarded transport restore (#904), and stops on a real destination loss or the owner's off. Card disappearance
/// during recovery is not an owner stop. Replies play while it is on (#227) through
/// the capture's echo canceller, so the mic stays open and Mick can talk over them (#269). "Mask mic while
/// speaking" restores the #227 behaviour (silence to the host while a reply is audible) for A/B comparison.
/// With headphones as the output when listening starts, capture runs without voice processing so they keep their
/// route, and the mic is silenced while replies play (#343).
struct AmbientListeningCardContent: View {
    let binding: AmbientAudioBinding
    let hostName: String
    let playback: ReplyPlaybackController
    let echoGuard: AmbientReplyEchoGuard
    let connections: HostConnectionStore
    @State private var controller: AmbientListeningController
    @AppStorage("ambient.masksDuringReplies") private var masksDuringReplies = false
    #if os(macOS)
    @AppStorage("ambient.pauseForSuperwhisper") private var pauseForSuperwhisper = true
    #endif
    @Environment(\.scenePhase) private var scenePhase

    init(
        binding: AmbientAudioBinding, hostName: String,
        connections: HostConnectionStore, audioSession: AudioRouteModel, playback: ReplyPlaybackController,
        echoGuard: AmbientReplyEchoGuard, diagnostics: DeviceDiagnostics
    ) {
        self.binding = binding
        self.hostName = hostName
        self.playback = playback
        self.echoGuard = echoGuard
        self.connections = connections
        let controller = connections.ambientController ?? AmbientListeningController(
            preferenceDefaults: .standard, requestPermission: requestMicrophonePermission,
            makeStreamer: { send in
                try await audioSession.activate()
                #if os(macOS) && !SWIFT_PACKAGE
                let capture = echoGuard.macAmbientCapture(makeCanceller: HailApp.makeEchoCanceller)
                #else
                // Headphones keep their A2DP route only without voice processing (#343).
                let capture = try echoGuard.ambientCapture(mode: StationPlatform.ambientCaptureMode)
                #endif
                return AmbientAudioStreamer(capture: capture, send: send)
            },
            releaseSession: { await audioSession.deactivate() },
            send: { [weak connections] payload, binding in
                guard let connections else { throw HostConnectionFailure.notReady }
                try await connections.sendAudio(payload, to: binding)
            }
        )
        controller.diagnostics = diagnostics
        // From the controller, not a view update, so the flag stays right in the background (#282).
        controller.onListeningChange = { [weak connections] listening in connections?.ambientStreaming = listening }
        controller.onUnexpectedStop = { AmbientStopNotifier.post($0) }
        controller.reconnect.onNotice = AmbientStopNotifier.reconnected
        _controller = State(initialValue: controller)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { controller.ambientEnabled }, set: { on in
                if on { AmbientStopNotifier.requestAuthorization() }
                Task { on ? await controller.turnOn(for: binding) : await controller.turnOff() }
            })) {
                Label("Ambient listening", systemImage: "ear")
                    .font(.headline)
            }
            .disabled(!controller.ambientEnabled && !controller.canStart(binding))
            .accessibilityIdentifier("station.ambient-toggle")
            Toggle("Mask mic while speaking", isOn: $masksDuringReplies)
                .font(.subheadline)
                .accessibilityHint("Sends silence while a reply plays, instead of relying on echo cancellation")
                .accessibilityIdentifier("station.ambient-mask-toggle")
            #if os(macOS)
            Toggle("Pause listening and replies during Superwhisper input", isOn: $pauseForSuperwhisper)
                .font(.subheadline)
                .accessibilityIdentifier("station.ambient.superwhisper")
            #endif
            OverheardSettingsView(connections: connections)
            if let status = controller.reconnect.status {
                Label(status, systemImage: "arrow.trianglehead.2.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("station.ambient-reconnecting")
            } else if controller.isListeningForPrivacyExit, controller.captureBinding == binding {
                Label("Listening locally for the privacy exit phrase", systemImage: "lock.fill")
                    .font(.subheadline.weight(.semibold))
            } else if controller.isListening, dictationPaused {
                Label("Paused for dictation", systemImage: "pause.circle.fill")
                    .font(.subheadline.bold())
                    .accessibilityHint("The microphone stays on. Ambient audio is replaced with silence.")
                    .accessibilityIdentifier("station.ambient.dictation-paused")
            } else if controller.isListening, playback.isReplyAudioOutputBusy {
                Label("Speaking", systemImage: "speaker.wave.2.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(.blue, in: Capsule())
                    .accessibilityLabel(echoGuard.isMasking
                        ? "Speaking a reply: sending silence to \(hostName) until it finishes"
                        : "Speaking a reply: still listening, with echo cancellation")
                    .accessibilityIdentifier("station.ambient-speaking")
            } else if controller.isListening {
                Label("Listening", systemImage: "mic.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(.red, in: Capsule())
                    .accessibilityLabel("Listening: sending microphone audio to \(hostName)")
                    .accessibilityIdentifier("station.ambient-listening")
            } else if let handoff = controller.handoff, case .movedAway = handoff {
                // Another device took listening over (#366): where it went, not an error, and one tap back.
                AmbientMovedAwayView(handoff: handoff) {
                    Task { await controller.moveConversationHere(for: binding) }
                }
            } else if let paused = controller.pausedReason {
                // Another app has the microphone (#445): still on, and it resumes by itself.
                Label(paused, systemImage: "pause.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHint("Listening resumes when the other app releases the microphone")
                    .accessibilityIdentifier("station.ambient-paused")
            } else if let reason = controller.stopReason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("station.ambient-stop-reason")
            } else if controller.ambientEnabled, !controller.isOn {
                Text("Ambient enabled · not streaming")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("Sends this room's audio to \(hostName) while Hailing Station is open.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            listeningNotices
        }
        .animation(.easeInOut(duration: 0.25), value: controller.handoff)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onChange(of: controller.canStart(binding)) { _, ready in
            // The private stream may finish retiring before or after the host confirms Off.
            if ready { Task { await controller.update(binding: currentBinding, scene: scene) } }
        }
        .onChange(of: currentBinding) { _, _ in
            Task { await controller.update(binding: currentBinding, scene: scene) }
        }
        .onChange(of: scenePhase) { _, _ in
            Task { await controller.update(binding: currentBinding, scene: scene) }
        }
        .onAppear {
            connections.ambientController = controller
            Task { await controller.update(binding: currentBinding, scene: scene) }
            connections.onAmbientMovedHere = { [controller] host, from in controller.movedHere(from: from, host: host) }
        }
        .onAppear { echoGuard.masksDuringReplies = masksDuringReplies }
        .onChange(of: masksDuringReplies) { _, masks in echoGuard.masksDuringReplies = masks }
        .modifier(StationMenuListeningPublisher(controller: controller, binding: binding))
    }
}

extension AmbientListeningCardContent {
    @ViewBuilder private var listeningNotices: some View {
        if controller.isListening, connections.ownerVoiceUnrecognized.contains(binding.hostID) {
            OwnerVoiceUnrecognizedView()
        }
        if controller.isListening, let media = connections.mediaMode[binding.hostID] {
            MediaModeStatusView(status: media)
        }
        // The privacy switch (#735 S-6): while listening on a host that takes it, and while privacy is confirmed
        // on but the host stopped listening, so it can be turned off.
        if connections.showsPrivacySwitch(binding.hostID, listening: controller.isListening) {
            PrivacySwitchView(connections: connections, hostID: binding.hostID,
                              listening: controller.isListening || controller.isListeningForPrivacyExit)
        }
        if controller.isListening, let handoff = controller.handoff, case .movedHere = handoff {
            // This device took listening over (#366): a brief, calm confirmation.
            Label(handoff.status, systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.multicolor)
                .transition(.opacity)
                .accessibilityLabel(handoff.accessibilityLabel)
                .accessibilityIdentifier("station.ambient-moved-here")
        }
    }

    private var dictationPaused: Bool {
        #if os(macOS)
        echoGuard.dictation.isPaused
        #else
        false
        #endif
    }

    private var scene: AmbientScene {
        switch scenePhase {
        case .active: .active
        case .background: .background
        default: .inactive
        }
    }
}

extension AmbientListeningCardContent {
    /// Only pending recovery keeps the card through an unavailable destination. A notice has no capture lifetime.
    /// Only a current confirmed binding can resume.
    private var currentBinding: AmbientAudioBinding? {
        AmbientRestorePresentation(controller: controller, confirmedBinding:
            connections.ambientBinding(host: binding.hostID, targetID: binding.targetID)).resumeBinding
    }
}

#if !SWIFT_PACKAGE
/// RightyO does not recognise the owner's voice on this input (rightyo#164): say so, instead of owner-only features
/// failing silently, and point to enrolment on this mic. It clears by itself once the voice is recognised.
struct OwnerVoiceUnrecognizedView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Your voice isn't recognised on this mic", systemImage: "person.crop.circle.badge.questionmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("Stop confirmations, voice mute and Just me need it. Enroll your voice on this input: see RightyO's "
                + "docs/speaker-enrollment.md, \u{201C}A new microphone or input\u{201D}.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("station.ambient-owner-voice")
    }
}

/// The privacy switch and indicator (#735 S-6). It shows what the host confirmed, never the tap: PRIVATE only once the
/// host's notice says so on this live connection; anything unconfirmed (no notice yet, a tap waiting for its notice,
/// a connection that dropped) reads "Recording may be on". Re-checked each second, so a tap that is never answered
/// stops waiting and a lapsed notice stops counting.
struct PrivacySwitchView: View {
    let connections: HostConnectionStore
    let hostID: HostEndpoint.Identifier
    let listening: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let status = connections.privacySwitch(hostID, listening: listening, now: context.date)
            let generation = connections.snapshots[hostID]?.connectionGeneration
            VStack(alignment: .leading, spacing: 4) {
                PrivacySwitchControl(status: status, request: { on in
                    Task {
                        let current = connections.privacySwitch(hostID)
                        guard let generation, connections.snapshots[hostID]?.connectionGeneration == generation,
                              !current.pending, current.nextRequestOn == on else { return }
                        try? await connections.setPrivacy(on: on, host: hostID)
                    }
                }, title: {
                    Label(status.title, systemImage: status.isPrivate ? "lock.fill" : "mic.fill")
                        .accessibilityIdentifier(status.shown == .privateListeningUnavailable
                            ? "station.privacy-unavailable" : "station.privacy-title")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(status.isPrivate ? Color.green : Color.orange)
                })
                .accessibilityIdentifier("station.privacy-switch")
                HStack(spacing: 6) {
                    if status.pending {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityIdentifier("station.privacy-pending")
                    }
                    Text(detail(for: status))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("station.privacy-status")
            }
        }
    }

    private func detail(for status: PrivacySwitchStatus) -> String {
        guard status.isPrivate, !status.heldElsewhere, !listening, let controller = connections.ambientController,
              controller.ambientEnabled, controller.handoff == nil else { return status.detail }
        return "Ambient is paused here. Listening can resume when the Mac confirms privacy is off."
    }
}

/// The owner's spoken media mode (#612): while it is on, replies stop because RightyO hears only the assistant's
/// name, so the card says so and how it ends. Read-only: whether the device may turn it off is Mick's call.
struct MediaModeStatusView: View {
    let status: MediaModeStatus

    var body: some View {
        // Re-checked each minute, so a mode past its end stops showing even if the host's "off" never arrives.
        TimelineView(.everyMinute) { context in
            if let detail = status.detail(now: context.date) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Media mode is on", systemImage: "tv")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.indigo)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("station.ambient-media-mode")
            }
        }
    }
}

/// The pinned row owns the move action in the new shell. Keep it in the card for the classic Station.
struct AmbientMovedAwayView: View {
    let handoff: AmbientHandoff
    let listenHere: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            status
            if !StationRedesignLaunch.flags.isOn(.shell) { button }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("station.ambient-moved")
    }

    private var status: some View {
        Label {
            Text("Ambient armed · \(handoff.status)")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Ambient armed. \(handoff.accessibilityLabel)")
        .accessibilityIdentifier("station.ambient-moved-status")
    }

    private var button: some View {
        Button(action: listenHere) {
            Label(AmbientHandoff.listenHereTitle, systemImage: "ear")
                .font(.headline)
                .padding(.horizontal, 6)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .accessibilityHint("Moves ambient listening and replies to this device")
        .accessibilityIdentifier("station.ambient-listen-here")
    }

    /// The device that has listening now, by class only.
    private var symbol: String {
        guard case .movedAway(let kind) = handoff else { return "arrow.right.circle" }
        switch kind {
        case "pad": return "ipad.landscape"
        case "phone": return "iphone"
        case "mac": return "laptopcomputer"
        default: return "arrow.right.circle"
        }
    }
}

/// Tells Mick when ambient listening stops while another app is in front (#287): a banner with the reason and
/// the default sound. In the foreground the card already shows the reason, so nothing is posted.
@MainActor
enum AmbientStopNotifier {
    #if os(iOS)
    private static var lastHapticNotice: UUID?
    #endif
    static func reconnected(_ notice: AmbientListeningReconnect.Notice) {
        #if os(iOS)
        // A late refusal replaces this outcome; it must not produce a second haptic for the same drop.
        if lastHapticNotice != notice.id {
            lastHapticNotice = notice.id
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        #endif
        StationPlatform.announce(notice.text)
        post(notice.text, title: notice.notificationTitle)
    }

    static func requestAuthorization() {
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    static func post(_ reason: String, title: String = "Hailing Station stopped listening") {
        guard !StationPlatform.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = reason
        content.sound = .default
        let request = UNNotificationRequest(identifier: "ambient-stop", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

/// The "Diagnostics logging" switch (#234). Off by default and remembered. Off records and sends nothing and
/// clears what was kept; on keeps a short event log (never audio or words) and sends it only to a Mac whose
/// haild runs with `--device-diagnostics`.
struct DiagnosticsLoggingCard: View {
    let diagnostics: DeviceDiagnostics
    let collectingHost: HostConnectionSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { diagnostics.isEnabled }, set: { diagnostics.setEnabled($0) })) {
                Label("Diagnostics logging", systemImage: "list.bullet.rectangle")
                    .font(.headline)
            }
            .accessibilityIdentifier("station.diagnostics-toggle")
            Text(explanation)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("station.diagnostics-status")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var explanation: String {
        guard diagnostics.isEnabled else {
            return "Off. Nothing is recorded or sent. When on, connection and audio events (never audio or words) "
                + "go to a Mac that collects them, to help find why listening stopped."
        }
        guard let collectingHost else {
            return "On, but no connected Mac is collecting. Start haild with --device-diagnostics. "
                + "Keeping the last \(diagnostics.bufferedCount) events here until one does."
        }
        return "On. Sending connection and audio events (never audio or words) to \(collectingHost.endpoint.name)."
    }
}

/// TCC invokes the callback on an arbitrary queue, so this bridge must not inherit the view's MainActor.
private func requestMicrophonePermission() async -> Bool {
    await StationPlatform.requestMicrophone()
}

extension TranscriptionLabView {
    /// Takes capture suppression for a new capture (#91), registering whether it is live (#760). An owner still
    /// holding from an earlier teardown re-arms it, in case a heal dropped that hold meanwhile.
    @MainActor
    func takeCaptureExclusivity() {
        CapturePlaybackSuppression.liveness[captureOwnerID] = { [self] in
            isStarting || isRecording || isFinalizing || isInterrupting || startTask != nil
        }
        if ownsCaptureSuppression { onCaptureWillBegin?(captureOwnerID) }
        beginCaptureExclusivity()
    }
}

@MainActor
enum StationUITestReset {
    static var didRun = false
}

#endif

#if os(macOS)
extension StationRootView {
    var sessionComposer: some View {
        MacSessionComposer(destination: destination, store: connections, dictation: echoGuard.dictation)
    }
}

/// A draft belongs to the confirmed socket and selection on which editing began. Reconnection or
/// A → B → A needs an explicit readdress, even when the label looks the same.
@MainActor @Observable
final class MacSessionDraft {
    private(set) var text = ""
    private(set) var recipient: TalkDestinationBinding?
    private(set) var sending = false
    private(set) var problem: String?
    @ObservationIgnored weak var editor: NSTextView?

    func edit(_ text: String, to binding: TalkDestinationBinding?) {
        if self.text.isEmpty || text.isEmpty { recipient = text.isEmpty ? nil : binding }
        self.text = text
        problem = nil
    }

    func readdress(to binding: TalkDestinationBinding) {
        guard !sending else { return }
        recipient = binding
        problem = nil
    }

    func canSend(to binding: TalkDestinationBinding?) -> Bool {
        !sending && binding != nil && binding == recipient && text.contains { !$0.isWhitespace }
    }

    @discardableResult
    func submit(to binding: TalkDestinationBinding?, via store: HostConnectionStore) -> Task<Void, Never>? {
        guard let binding, canSend(to: binding) else { return nil }
        sending = true
        problem = nil
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Task { @MainActor [text] in
            defer { sending = false }
            do {
                // Plain frames reject line breaks. Preserve them in a single negotiated paste,
                // never by splitting a draft into multiple commands.
                let paste = message.contains(where: \.isNewline) || message.count > 2_000
                    || message.utf8.count > PayloadLimits.maxTextBytes
                let target = binding.destination
                if paste && !store.acceptsPaste(host: target.endpointID, targetID: target.targetID) {
                    problem = "This session needs a shorter, single-line message."
                    return
                }
                try await store.sendFinalText(paste ? "" : message, pasted: paste ? PastedDraft(message) : nil,
                                              to: binding)
                if self.text == text { edit("", to: nil) }
            } catch let error as PastedDraft.Problem {
                problem = error.message
            } catch {
                problem = "Send failed. Check the session before trying again."
            }
        }
    }
}

/// Outside both navigation layouts so moving between Station, Sessions and Settings preserves focus and draft.
struct MacSessionComposer: View {
    let destination: Destination?
    let store: HostConnectionStore
    let dictation: ExternalDictationMonitor
    @AppStorage("ambient.pauseForSuperwhisper") private var pauseForSuperwhisper = true
    @State private var draft = MacSessionDraft()

    private var binding: TalkDestinationBinding? {
        guard let destination, store.snapshots[destination.hostID]?.capabilities.contains("send_text") == true
        else { return nil }
        return store.talkBinding(for: .init(endpointID: destination.hostID, targetID: destination.target.id))
    }

    var body: some View {
        let target = binding
        let label = target == nil ? "Choose a connected session" : destination?.label ?? "Session"
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            HStack {
                Button {
                    if let editor = draft.editor { editor.window?.makeFirstResponder(editor) }
                } label: {
                    Label(label, systemImage: "text.cursor").lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Focus message field (⌘L)")
                .keyboardShortcut("l", modifiers: .command)
                .accessibilityLabel("Write to \(label)")
                .accessibilityIdentifier("station.message.target")
                .disabled(target == nil)
                Spacer()
                if dictation.isPaused {
                    Label("Paused for dictation", systemImage: "pause.circle.fill")
                }
                if let host = destination?.hostID, store.privacySwitch(host).isPrivate {
                    Label("Privacy on · Text will be sent", systemImage: "hand.raised")
                }
            }
            .font(.callout)
            HStack {
                MacMessageEditor(draft: draft, binding: target, store: store, label: label)
                    .frame(height: 48)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                    .accessibilityIdentifier("station.message.editor")
                Button("Send", systemImage: "arrow.up.circle.fill") { draft.submit(to: target, via: store) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSend(to: target))
                    .accessibilityIdentifier("station.message.send")
            }
            if let target, !draft.text.isEmpty, draft.recipient != target {
                Button("Session changed. Address draft to \(label)") { draft.readdress(to: target) }
                    .disabled(draft.sending)
            } else if let problem = draft.problem {
                Text(problem).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 8)
        .background(.bar)
        .onChange(of: pauseForSuperwhisper, initial: true) { _, enabled in
            dictation.setEnabled(enabled)
        }
    }
}

struct MacMessageEditor: NSViewRepresentable {
    let draft: MacSessionDraft
    let binding: TalkDestinationBinding?
    let store: HostConnectionStore
    let label: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let editor = Editor(frame: NSRect(x: 0, y: 0, width: 240, height: 48))
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .preferredFont(forTextStyle: .body)
        editor.textContainerInset = NSSize(width: 4, height: 5)
        editor.autoresizingMask = [.width]
        editor.isVerticallyResizable = true
        editor.minSize = NSSize(width: 0, height: 48)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.focusRingType = .exterior
        editor.setAccessibilityHelp("Type or dictate. Return sends. Shift-Return inserts a new line.")
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = editor
        draft.editor = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        editor.setAccessibilityLabel("Message to \(label)")
        editor.isEditable = binding != nil
        editor.change = { draft.edit($0, to: binding) }
        editor.submit = { draft.submit(to: binding, via: store) }
        if editor.string != draft.text {
            editor.string = draft.text
            editor.undoManager?.removeAllActions(withTarget: editor)
        }
    }

    final class Editor: NSTextView {
        var change: ((String) -> Void)?
        var submit: (() -> Void)?

        override func didChangeText() {
            super.didChangeText()
            change?(string)
        }

        override func insertNewline(_ sender: Any?) {
            handleReturn(shift: NSApp?.currentEvent?.modifierFlags.contains(.shift) == true)
        }

        func handleReturn(shift: Bool) {
            if shift || hasMarkedText() {
                super.insertNewline(nil)
            } else {
                submit?()
            }
        }
    }
}
#endif
