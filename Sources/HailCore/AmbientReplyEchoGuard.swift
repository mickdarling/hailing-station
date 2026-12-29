// Reply routing through the capture engine (#269) stays beside the guard/player it changes, within the four-file budget.
// swiftlint:disable file_length
public import AVFAudio
import HailProtocol
import Observation
import Synchronization

/// Internal task factory so tests can count actual drainer allocations without scheduler timing.
typealias MaskingReportTaskFactory = @Sendable (@escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never>

/// Keeps the phone's own reply out of the ambient stream (#227): while a reply is audible, and for a short tail
/// after, ambient capture yields zeroed samples (timing and sequence numbers unchanged) so RightyO never hears it.
/// With `echoCancelledCapture()` (#269) replies play through the capture's voice-processing engine instead, so the
/// mic stays open while a reply plays and Mick can talk over it; masking then applies only if `masksDuringReplies`
/// is set (an A/B switch), the reply could not be routed through the capture engine, or that engine is plain
/// capture without voice processing (#343, #356).
/// Masking rises synchronously in the guarded player before any call that can make audio audible, and falls,
/// after the tail, by following `ReplyPlaybackController.isReplyAudioOutputBusy`.
public final class AmbientReplyEchoGuard: Sendable {
    public static let defaultTail: Duration = .milliseconds(400)
    public typealias Now = @Sendable () -> ContinuousClock.Instant

    private struct State {
        var audible = false
        var quietAt: ContinuousClock.Instant?
        var following = false
        var routedThroughCapture = false
        var masksDuringReplies = false
        var tapActive = false
        var tapQuietAt: ContinuousClock.Instant?
        var report: MaskingReport?
        let pending = MaskingTransitions()
        var recordingState: DiagnosticRecordingState?
        var pendingGeneration: UInt64?
        var maskingWake: AsyncStream<Void>.Continuation?
        #if os(macOS)
        var dictating = false
        var discardThrough: ContinuousClock.Instant?
        var liveEchoPreference: MacAmbientEchoPreference?
        var reply: UInt64 = 0
        var replyEnablement: UInt64?
        var hardMaskRevision: UInt64 = 0
        #endif
    }

    /// P4b1 is opt-in and inert: P4b2 must supply fresh flags/window and handle the content-free signal.
    public let segmentOnsetGate: ReplySegmentOnsetGate
    let proactiveActivity: ProactiveAudioActivity
    let speechActivity = AmbientSpeechActivity()
    private let onsetTap = Mutex<ReplySegmentOnsetTap?>(nil)
    private let state = Mutex(State())
    private let route = ReplyRoute()
    private let tail: Duration
    private let now: Now
    private let reportTask: MaskingReportTaskFactory
    #if os(macOS)
    /// The station owns this observer across route changes, reconnects and card replacements.
    @MainActor private var dictationMonitor: ExternalDictationMonitor?
    @MainActor private weak var dictationPlayback: ReplyPlaybackController?
    #endif
    @MainActor fileprivate weak var ambientInput: AVAudioEngineCapture?

    /// Only the native input started through this window's guard can confirm ambient capture.
    @MainActor public var ambientInputEngineState: MicEngineState { ambientInput?.inputEngineState ?? .unknown }

    @MainActor private(set) var maskingReportDrainer: MaskingReportDrainer?
    @MainActor public weak var diagnostics: DeviceDiagnostics? {
        didSet {
            if let diagnostics, diagnostics === oldValue { return }
            let recording = diagnostics?.recordingState
            state.withLock {
                $0.recordingState = recording
                $0.pending.clear()
                $0.report?.generation = nil
            }
        }
    }

    public convenience init(tail: Duration = defaultTail, now: @escaping Now = { ContinuousClock.now }) {
        self.init(tail: tail, now: now, reportTask: { operation in
            Task { @MainActor in await operation() }
        })
    }

    init(tail: Duration = defaultTail, now: @escaping Now = { ContinuousClock.now },
         reportTask: @escaping MaskingReportTaskFactory) {
        self.tail = tail
        self.now = now
        self.reportTask = reportTask
        segmentOnsetGate = ReplySegmentOnsetGate(tail: tail, now: now)
        proactiveActivity = ProactiveAudioActivity(now: now)
    }

    /// Records whether reply audio is audible now. Becoming inaudible starts the tail; it never shortens one.
    public func setReplyAudible(_ audible: Bool) {
        let instant = now()
        state.withLock { state in
            if audible {
                #if os(macOS)
                if !state.audible, state.quietAt.map({ instant < $0 }) != true {
                    state.reply &+= 1
                    state.replyEnablement = state.liveEchoPreference?.enabledRevision
                }
                #endif
                state.audible = true
                state.quietAt = nil
            } else if state.audible {
                state.audible = false
                state.quietAt = instant.advanced(by: tail)
            }
        }
    }

    /// Tap capture always masks ambient, including when replies use echo cancellation (#935).
    /// An off edge starts the same tail as reply masking; repeated reports never extend it.
    @MainActor
    func setTapCaptureActive(_ active: Bool) {
        let instant = now()
        let changed = state.withLock { state in
            guard state.tapActive != active else { return false }
            #if os(macOS)
            if active { state.hardMaskRevision &+= 1 }
            #endif
            state.tapActive = active
            state.tapQuietAt = active ? nil : instant.advanced(by: tail)
            return true
        }
        guard changed else { return }
        flushMaskingDiagnostics()
        var fields: [DiagnosticField: DiagnosticValue] = [
            .state: .token(active ? "tap_to_talk_start" : "tap_to_talk_end"), .on: .boolean(active)
        ]
        if !active { fields[.ms] = .integer(Int64(tail / .milliseconds(1))) }
        diagnostics?.record(.echoGuard, fields)
    }

    /// Whether replies currently play through the capture engine's echo canceller.
    public var isEchoCancelling: Bool { state.withLock { $0.routedThroughCapture } }

    func setRoutedThroughCapture(_ routed: Bool) {
        state.withLock { $0.routedThroughCapture = routed }
    }

    @MainActor
    public func guarding(_ player: any ReplyAudioPlaying) -> any ReplyAudioPlaying {
        route.player = player as? any CaptureRoutedReplies
        return EchoGuardedReplyPlayer(player: player, echoGuard: self)
    }

    /// Silences each buffer as it leaves the tap, before any conversion backlog, while masking.
    public func masking(_ capture: any AudioCapturing) -> any AudioCapturing {
        EchoMaskedCapture(capture: capture, echoGuard: self)
    }

    /// Voice-processing capture whose engine also plays replies while it runs, so Apple's echo canceller removes
    /// them from the mic (#269). Masking stays as the fallback when the guarded player is not a PCM16AudioPlayer.
    /// Call after `ManagedAudioSession` has activated a play-and-record session.
    @MainActor
    public func echoCancelledCapture() throws -> any AudioCapturing {
        try echoCancelledCapture(using: Self.voiceProcessingCapture)
    }

    /// Ambient engines restart themselves when they stall (#443). A restart also drops a reply the stall froze on
    /// the same engine, so the playback queue and the guard's masking move on instead of waiting forever.
    @MainActor
    static func watchingForStalls(_ capture: any AudioCapturing, _ routing: CaptureReplyRouting) -> any AudioCapturing {
        guard let engineCapture = capture as? AVAudioEngineCapture else { return capture }
        if engineCapture.stallPolicy == nil { engineCapture.stallPolicy = .ambient }
        engineCapture.onEngineRestarted = { [weak routing] in routing?.engineRestarted() }
        return engineCapture
    }

    /// Ambient capture for `mode` (#343). Voice processing echo-cancels replies through the capture engine. Plain
    /// capture, for headphone routes, also plays replies through its own engine (#356): replies on a second engine
    /// beside the plain capture engine stuttered on A2DP. Nothing cancels echo there, so the guard keeps silencing
    /// the mic while a reply is audible. `plainCapture` makes the engine capture for plain mode.
    @MainActor
    public func ambientCapture(
        mode: AmbientCaptureMode,
        plainCapture: @MainActor (AVAudioEngine) -> any AudioCapturing = { AVAudioEngineCapture(engine: $0) }
    ) throws -> any AudioCapturing {
        try ambientCapture(mode: mode, referenceSink: nil, plainCapture: plainCapture)
    }

    /// Voice-processing capture that does not duck reply output, which otherwise left replies inaudible (#227).
    @MainActor
    public static func voiceProcessingCapture(engine: AVAudioEngine = AVAudioEngine()) throws -> AVAudioEngineCapture {
        let capture = try AmbientAudioStreamer.voiceProcessingCapture(engine: engine)
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = replyDucking
        return capture
    }

    static let replyDucking = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
        enableAdvancedDucking: ObjCBool(false), duckingLevel: .min
    )
}

extension AmbientReplyEchoGuard {
    /// Lowers masking, after the tail, when `playback` stops being audible. Only the first call takes effect.
    @MainActor
    public func follow(_ playback: ReplyPlaybackController) {
        guard state.withLock({ state in
            defer { state.following = true }
            return !state.following
        }) else { return }
        (playback.player as? EchoGuardedReplyPlayer)?.playback = playback
        playback.wireProactiveActivity(self)
        playback.holdState.speech = speechActivity
        speechActivity.onChange { [weak playback] in
            Task { @MainActor in playback?.refreshAmbientHold() }
        }
        #if os(macOS)
        dictationPlayback = playback
        playback.setHold(.externalDictation, active: state.withLock { $0.dictating })
        #endif
        track(playback)
    }

    /// Observes every input of the busy flag, past its short-circuit, so masking never outlasts an idle tail.
    @MainActor
    private func track(_ playback: ReplyPlaybackController) {
        let audible = withObservationTracking {
            _ = (playback.activeKey, playback.isPaused, playback.isMuted, playback.isCaptureSuppressed)
            return playback.isReplyAudioOutputBusy
        } onChange: { [weak self, weak playback] in
            Task { @MainActor in
                guard let self, let playback else { return }
                self.track(playback)
            }
        }
        setReplyAudible(audible)
    }
}

extension AmbientReplyEchoGuard {
    /// A/B switch (#269): zero the mic during replies even when they are echo-cancelled.
    public var masksDuringReplies: Bool {
        get { state.withLock { $0.masksDuringReplies } }
        set {
            state.withLock {
                #if os(macOS)
                if newValue, !$0.masksDuringReplies { $0.hardMaskRevision &+= 1 }
                #endif
                $0.masksDuringReplies = newValue
            }
        }
    }

    #if os(macOS)
    @MainActor
    public var dictation: ExternalDictationMonitor {
        if let dictationMonitor { return dictationMonitor }
        let monitor = ExternalDictationMonitor(probe: MacDictationProbe()) { [weak self] in self?.setDictating($0) }
        dictationMonitor = monitor
        return monitor
    }

    @MainActor func setDictating(_ active: Bool) {
        let instant = now()
        state.withLock { state in
            guard state.dictating != active else { return }
            state.dictating = active
            // Retire any prepared echo replacement. A delayed input from this span stays suppressed
            // even if the capture forwarder first sees it after the settle timer fired.
            if active { state.hardMaskRevision &+= 1 } else { state.discardThrough = instant }
        }
        dictationPlayback?.setHold(.externalDictation, active: active)
    }

    fileprivate func withholdForDictation(_ capturedAt: ContinuousClock.Instant) -> Bool {
        state.withLock { $0.dictating || ($0.discardThrough.map { capturedAt <= $0 } ?? false) }
    }

    struct EchoPolicy: Equatable, Sendable {
        let reply: UInt64
        let enablement: UInt64?
        let hardMaskRevision: UInt64
    }

    @MainActor
    public func macAmbientCapture(
        makeCanceller: @escaping @Sendable () -> (any LiveFrameEchoCanceller)?
    ) -> any AudioCapturing {
        let engine = AVAudioEngine()
        _ = engine.mainMixerNode
        return macAmbientCapture(engine: engine, options: .init(preference: .shared, makeCanceller: makeCanceller))
    }

    @MainActor
    func macAmbientCapture(engine: AVAudioEngine, options: AmbientLiveEchoCapture.Options) -> any AudioCapturing {
        state.withLock { $0.liveEchoPreference = options.preference }
        let routing = CaptureReplyRouting(engine: engine, route: route, echoGuard: self, cancelsEcho: false)
        let input = AVAudioEngineCapture(engine: engine, notificationCenter: .default, operations: options.capture)
        input.liveEcho = AmbientLiveEchoCapture(engine: engine, routing: routing, guard: self, options: options)
        return EchoMaskedCapture(capture: Self.watchingForStalls(input, routing), echoGuard: self, routing: routing)
    }

    var echoPolicy: EchoPolicy { state.withLock { Self.echoPolicy($0) } }

    private static func echoPolicy(_ state: State) -> EchoPolicy {
        EchoPolicy(reply: state.reply, enablement: state.replyEnablement, hardMaskRevision: state.hardMaskRevision)
    }
    #endif

    @MainActor
    private func echoCancelledCapture(using make: (AVAudioEngine) throws -> any AudioCapturing)
        throws -> any AudioCapturing {
        let engine = AVAudioEngine()
        _ = engine.mainMixerNode // Wire the output path before the engine first starts.
        let capture = try make(engine)
        let routing = CaptureReplyRouting(engine: engine, route: route, echoGuard: self, cancelsEcho: true)
        return EchoMaskedCapture(capture: Self.watchingForStalls(capture, routing), echoGuard: self, routing: routing)
    }

    @MainActor
    func ambientCapture(
        mode: AmbientCaptureMode, referenceSink: AmbientEchoReferenceCapture.Sink?,
        referenceOperations: AmbientEchoReferenceCapture.Operations? = nil,
        plainCapture: @MainActor (AVAudioEngine) -> any AudioCapturing = { AVAudioEngineCapture(engine: $0) },
        voiceCapture: @MainActor (AVAudioEngine) throws -> any AudioCapturing = {
            try AmbientReplyEchoGuard.voiceProcessingCapture(engine: $0)
        }
    ) throws -> any AudioCapturing {
        switch mode {
        case .voiceProcessing: return try echoCancelledCapture(using: voiceCapture)
        case .plain:
            let engine = AVAudioEngine()
            _ = engine.mainMixerNode // Wire the output path before the engine first starts.
            let routing = CaptureReplyRouting(engine: engine, route: route, echoGuard: self, cancelsEcho: false)
            let input: any AudioCapturing
            if let referenceSink {
                input = AmbientEchoReferenceCapture.make(engine: engine, sink: referenceSink,
                                                         operations: referenceOperations ?? .live)
            } else {
                input = plainCapture(engine)
            }
            let capture = Self.watchingForStalls(input, routing)
            return EchoMaskedCapture(capture: capture, echoGuard: self, routing: routing)
        }
    }
}

/// One owner per capture. Weak callbacks avoid retaining the guard while the drainer awaits a wake.
/// The callback and handle also let tests exercise a queued stale wake and await termination directly.
final class MaskingReportDrainer: Sendable {
    let token: UUID
    let wake: AsyncStream<Void>.Continuation
    let drain: @MainActor @Sendable () -> Void
    let task: Task<Void, Never>

    init(token: UUID, wake: AsyncStream<Void>.Continuation,
         drain: @escaping @MainActor @Sendable () -> Void, task: Task<Void, Never>) {
        self.token = token
        self.wake = wake
        self.drain = drain
        self.task = task
    }

    func stop() { wake.finish(); task.cancel() }
    deinit { stop() }
}

enum MaskingReason: String, Sendable {
    case setting
    case replyNotRouted = "reply_not_routed"
    case plainCapture = "plain_capture"
    case tapToTalk = "tap_to_talk"
}

private enum MaskingCapture: String, Sendable {
    case plain, vpio, other

    init(_ mode: AmbientCaptureMode?) {
        switch mode {
        case .some(.plain): self = .plain
        case .some(.voiceProcessing): self = .vpio
        case .none: self = .other
        }
    }
}

/// All fields are scalars. A nil reason is a capture-mode snapshot, not a masking edge.
private struct MaskingTransition: Sendable {
    let reason: MaskingReason?
    let capture: MaskingCapture
    let masking: Bool
    let instant: ContinuousClock.Instant
    let since: ContinuousClock.Instant?
    let generation: UInt64
}

/// Sendability is provided by the enclosing State mutex: no ring reference escapes that lock.
/// Storage is allocated before capture starts; append/clear are O(1), with no copy-on-write storage.
private final class MaskingTransitions: @unchecked Sendable {
    private let storage = UnsafeMutableBufferPointer<MaskingTransition?>.allocate(capacity: DeviceDiagnostics.capacity)
    private var head = 0
    private(set) var length = 0
    private(set) var dropped = 0
    var isEmpty: Bool { length == 0 }

    init() { storage.initialize(repeating: nil) }
    deinit { storage.deinitialize(); storage.deallocate() }

    func clear() { head = 0; length = 0; dropped = 0 }

    func append(_ transition: MaskingTransition) {
        if length == storage.count {
            storage[head] = transition
            head = (head + 1) % storage.count
            dropped = min(Int(Int32.max), dropped + 1)
        } else {
            storage[(head + length) % storage.count] = transition
            length += 1
        }
    }

    /// The main actor preallocates the destination before taking the mutex; only scalar copies happen here.
    func drain(into destination: inout [MaskingTransition?]) -> (count: Int, dropped: Int) {
        for index in 0..<length { destination[index] = storage[(head + index) % storage.count] }
        let result = (length, dropped)
        clear()
        return result
    }
}

private struct MaskingReport: Sendable {
    let token: UUID // Internal lifecycle fence only; never included in diagnostics.
    let capture: MaskingCapture
    var reason: MaskingReason?
    var since: ContinuousClock.Instant?
    var generation: UInt64?
}

extension AmbientReplyEchoGuard {
    /// Never infer a new turn from our own output or its acoustic tail, even with VPIO.
    fileprivate func observeSpeech(_ buffer: AudioCaptureBuffer, capture: UUID) {
        let instant = buffer.capturedAt
        guard (.zero..<ProactiveAudioActivity.freshness).contains(now() - instant), state.withLock({ state in
            !state.audible && state.quietAt.map { instant < $0 } != true
                && !state.tapActive && state.tapQuietAt.map { instant < $0 } != true
        }) else { return }
        speechActivity.observe(buffer.pcmBuffer, capturedAt: instant, capture: capture)
    }

    /// True while either masking reason or its tail holds.
    public var isMasking: Bool {
        let instant = now()
        return state.withLock { state in
            #if os(macOS)
            if state.dictating { return true }
            #endif
            return Self.maskingReason(state, at: instant) != nil
        }
    }

    /// Zeroes the buffer's samples in place while masking, whatever its sample format. Returns whether it did.
    @discardableResult
    func silenceIfMasking(_ buffer: AVAudioPCMBuffer, capture: UUID? = nil) -> Bool {
        guard evaluateMask(capture: capture).reason != nil else { return false }
        Self.silence(buffer)
        return true
    }

    struct MaskDecision: Sendable {
        let reason: MaskingReason?
        let current: Bool
        #if os(macOS)
        let policy: EchoPolicy
        #endif
    }

    func evaluateMask(capture: UUID?) -> MaskDecision {
        let instant = now()
        let (decision, wake) = state.withLock { state in
            let reason = Self.maskingReason(state, at: instant)
            let current = capture != nil && state.report?.token == capture
            let wasEmpty = state.pending.isEmpty
            if current {
                Self.updateReport(&state, reason: reason, at: instant)
            }
            #if os(macOS)
            let decision = MaskDecision(reason: reason, current: current, policy: Self.echoPolicy(state))
            #else
            let decision = MaskDecision(reason: reason, current: current)
            #endif
            return (decision, wasEmpty && !state.pending.isEmpty ? state.maskingWake : nil)
        }
        wake?.yield()
        return decision
    }

    static func silence(_ buffer: AVAudioPCMBuffer) {
        for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = channel.mData else { continue }
            data.initializeMemory(as: UInt8.self, repeating: 0, count: Int(channel.mDataByteSize))
        }
    }

    /// The same predicate as the sample zeroing path. Reasons have precedence only for reporting;
    /// changing the setting, routing, tap, or tail still has exactly its previous masking effect.
    private static func maskingReason(_ state: State, at instant: ContinuousClock.Instant) -> MaskingReason? {
        if state.tapActive || state.tapQuietAt.map({ instant < $0 }) == true { return .tapToTalk }
        guard state.masksDuringReplies || !state.routedThroughCapture,
              state.audible || state.quietAt.map({ instant < $0 }) == true else { return nil }
        if state.masksDuringReplies { return .setting }
        return state.report?.capture == .plain ? .plainCapture : .replyNotRouted
    }

    @MainActor
    func beginMaskingReport(_ token: UUID, mode: AmbientCaptureMode?) {
        maskingReportDrainer?.stop()
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let drain: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.state.withLock({ $0.report?.token == token }) else { return }
            self.flushMaskingDiagnostics()
        }
        let task = reportTask {
            for await _ in wakes {
                guard !Task.isCancelled else { return }
                drain()
            }
        }
        state.withLock { state in
            Self.updateReport(&state, reason: nil, at: now())
            state.report = MaskingReport(token: token, capture: MaskingCapture(mode),
                                         generation: state.recordingState?.generation)
            state.maskingWake = wake
        }
        maskingReportDrainer = MaskingReportDrainer(token: token, wake: wake, drain: drain, task: task)
        flushMaskingDiagnostics()
        diagnostics?.record(.captureState, [.capture: .token(mode?.rawValue ?? "other")])
    }

    @MainActor
    func endMaskingReport(_ token: UUID) {
        let ended = state.withLock { state in
            guard state.report?.token == token else { return false }
            Self.updateReport(&state, reason: nil, at: now())
            state.report = nil
            state.maskingWake = nil
            return true
        }
        guard ended else { return }
        maskingReportDrainer?.stop()
        maskingReportDrainer = nil
        flushMaskingDiagnostics()
    }
}

extension AmbientReplyEchoGuard {
    @MainActor
    func flushMaskingDiagnostics() {
        guard state.withLock({ !$0.pending.isEmpty }) else { return }
        var transitions = [MaskingTransition?](repeating: nil, count: DeviceDiagnostics.capacity)
        let (batch, generation, recording) = state.withLock { state in
            (state.pending.drain(into: &transitions), state.pendingGeneration, state.recordingState)
        }
        guard let diagnostics, let generation, let recording, recording === diagnostics.recordingState,
              diagnostics.isEnabled, diagnostics.generation == generation else { return }
        if batch.dropped > 0 {
            diagnostics.record(.eventsDropped, [.code: .token("app_buffer"), .count: .integer(Int64(batch.dropped))])
        }
        let anchor = now()
        let wallMilliseconds = Int64((Date().timeIntervalSince1970 * 1_000).rounded(.down))
        for index in 0..<batch.count {
            guard let transition = transitions[index], diagnostics.isEnabled,
                  diagnostics.generation == transition.generation else { continue }
            record(transition, diagnostics: diagnostics, anchor: anchor, wallMilliseconds: wallMilliseconds)
        }
    }

    @MainActor
    private func record(
        _ transition: MaskingTransition, diagnostics: DeviceDiagnostics,
        anchor: ContinuousClock.Instant, wallMilliseconds: Int64
    ) {
        let timestamp = max(0, wallMilliseconds + Self.milliseconds(anchor.duration(to: transition.instant)))
        guard let reason = transition.reason else {
            diagnostics.record(.captureState, [.capture: .token(transition.capture.rawValue)], timestamp: timestamp)
            return
        }
        var fields: [DiagnosticField: DiagnosticValue] = [
            .masking: .boolean(transition.masking), .reason: .token(reason.rawValue),
            .capture: .token(transition.capture.rawValue), .count: .integer(1)
        ]
        if !transition.masking, let since = transition.since {
            let elapsed = Self.milliseconds(since.duration(to: transition.instant))
            fields[.ms] = .integer(max(0, min(Int64(Int32.max), elapsed)))
        }
        diagnostics.record(.echoGuard, fields, timestamp: timestamp)
    }

    @MainActor
    private static func milliseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
    }

    private static func updateReport(
        _ state: inout State, reason: MaskingReason?, at instant: ContinuousClock.Instant
    ) {
        guard var report = state.report else { return }
        let generation = state.recordingState?.generation
        if report.generation != generation {
            report.reason = nil
            report.since = nil
            report.generation = generation
            state.pending.clear()
            if let generation {
                state.pending.append(MaskingTransition(reason: nil, capture: report.capture, masking: false,
                                                       instant: instant, since: nil, generation: generation))
            }
        }
        state.pendingGeneration = generation
        guard let generation, report.reason != reason else { state.report = report; return }
        if let previous = report.reason, let since = report.since {
            state.pending.append(MaskingTransition(reason: previous, capture: report.capture, masking: false,
                                                   instant: instant, since: since, generation: generation))
        }
        if let reason {
            state.pending.append(MaskingTransition(reason: reason, capture: report.capture, masking: true,
                                                   instant: instant, since: nil, generation: generation))
        }
        report.reason = reason
        report.since = reason == nil ? nil : instant
        state.report = report
    }
}

extension AmbientReplyEchoGuard {
    /// After a successful segment yield, retire only the reply tail. Call before closing the onset window.
    /// The last analysed window supplies the configured onset; both clocks must have passed the safe interval.
    @discardableResult
    public func endReplyTailForYield() -> Bool {
        let instant = now()
        return state.withLock { state in
            guard !state.audible, let quietAt = state.quietAt,
                  segmentOnsetGate.canEndReplyTail(at: instant, quietAt: quietAt) else { return false }
            state.quietAt = nil
            return true
        }
    }

    /// Installs/replaces the opt-in tap, closing its detector window.
    /// Never call on the main actor while capture is running: an in-flight callback holds the tap lock
    /// and may synchronously hop to main (as P4b2 wiring does), deadlocking a main-actor caller.
    public func configureSegmentOnset(
        input: @escaping @Sendable () -> ReplySegmentOnsetInput, onOnset: @escaping @Sendable () -> Void
    ) {
        onsetTap.withLock {
            segmentOnsetGate.closeWindow()
            $0 = ReplySegmentOnsetTap(input: input, onOnset: onOnset)
        }
    }

    /// Joins in-flight analysis/callbacks. Callbacks must not synchronously configure or stop the tap.
    /// Never call on the main actor while capture is running: an in-flight callback holds the tap lock
    /// and may synchronously hop to main (as P4b2 wiring does), deadlocking a main-actor caller.
    public func stopSegmentOnset() {
        onsetTap.withLock {
            $0 = nil
            segmentOnsetGate.closeWindow()
        }
    }

    func observeSegmentOnset(_ buffer: AVAudioPCMBuffer, afterAuthorization: () -> Void = {}) {
        guard segmentOnsetGate.isWindowOpen else { return }
        // A missed edge buffer is fine. A stale open reads authoritative input (nil when closed),
        // so analyse clears its state as usual.
        guard let tap = onsetTap.withLock({ $0 }) else { return }
        let input = tap.input()
        afterAuthorization() // Deterministic interleaving hook; production uses the empty default.
        onsetTap.withLock { current in
            guard current?.generation == tap.generation else { return }
            let fired = segmentOnsetGate.analyse(buffer, input: input)
            // Shutdown/replacement and firing share this lock; stop waits for any active callback.
            if fired, current?.generation == tap.generation { tap.onOnset() }
        }
    }
}

/// Raises the guard before every call that can make reply audio audible; a failed call lowers it (with the tail).
/// Each raise is re-checked one main-actor turn later against the followed controller, as a backstop.
@MainActor
final class EchoGuardedReplyPlayer: ReplyAudioPlaying {
    private let player: any ReplyAudioPlaying
    private let echoGuard: AmbientReplyEchoGuard
    weak var playback: ReplyPlaybackController?
    private var isMuted = false

    init(player: any ReplyAudioPlaying, echoGuard: AmbientReplyEchoGuard) {
        self.player = player
        self.echoGuard = echoGuard
    }

    /// The guarded player's gap counts (#737), when it keeps them: the app's reply player is always wrapped.
    var gapReporter: (any PlayoutGapReporting)? { player as? any PlayoutGapReporting }
    var pcmPlayer: PCM16AudioPlayer? { player as? PCM16AudioPlayer }

    func setTapCaptureActive(_ active: Bool) { echoGuard.setTapCaptureActive(active) }

    func flushMaskingDiagnostics() { echoGuard.flushMaskingDiagnostics() }

    func schedule(_ payload: AudioPayload, onPlayed: (@MainActor @Sendable () -> Void)?) throws {
        try audible { try player.schedule(payload, onPlayed: onPlayed) }
    }

    func resume() throws {
        try audible { try player.resume() }
    }

    func replaceQueue(with payloads: [AudioPayload], onPlayed: (@MainActor @Sendable () -> Void)?) throws {
        try audible { try player.replaceQueue(with: payloads, onPlayed: onPlayed) }
    }

    /// `isMuted` is already flipped here, so busy says whether unmuting is audible; idle or paused leaves it down.
    func setMuted(_ muted: Bool) {
        isMuted = muted
        if !muted, playback?.isReplyAudioOutputBusy ?? true { raise() }
        player.setMuted(muted)
    }

    func cancel() { player.cancel() }
    func pause() { player.pause() }

    private func raise() {
        echoGuard.setReplyAudible(true)
        Task { @MainActor [weak self] in
            guard let self, let playback else { return }
            echoGuard.setReplyAudible(playback.isReplyAudioOutputBusy)
        }
    }

    private func audible(_ operation: () throws -> Void) throws {
        if !isMuted { raise() }
        do {
            try operation()
        } catch {
            echoGuard.setReplyAudible(false)
            throw error
        }
    }
}

/// The reply player that echo-cancelled capture moves onto its engine. Only the main actor touches it.
final class ReplyRoute: @unchecked Sendable {
    @MainActor weak var player: (any CaptureRoutedReplies)? {
        didSet {
            #if os(macOS)
            echoAttachment?.revoke()
            echoAttachment = nil
            #endif
        }
    }
    #if os(macOS)
    @MainActor var echoAttachment: AmbientLiveEchoCapture.Revocation?
    #endif

    nonisolated init() {}
}

/// A reply player that can play through a capture engine (#269): `PCM16AudioPlayer`, or a test double.
@MainActor
protocol CaptureRoutedReplies: AnyObject {
    func route(through capture: AVAudioEngine?)
    var isRoutedThroughCapture: Bool { get }
    func isOnAnotherCapture(than capture: AVAudioEngine) -> Bool
    /// `capture` was stopped and started again after a stall (#443): if replies play through it, drop whatever the
    /// stall froze, firing its completions, so the next reply plays.
    func captureEngineRestarted(_ capture: AVAudioEngine)
}

/// Moves replies onto a running capture engine and back again, keeping the guard's routing flag truthful. The
/// flag means "echo-cancelled", so a plain engine (`cancelsEcho: false`) never lowers masking.
@MainActor
final class CaptureReplyRouting {
    private let engine: AVAudioEngine
    private let route: ReplyRoute
    private let echoGuard: AmbientReplyEchoGuard
    let cancelsEcho: Bool

    init(engine: AVAudioEngine, route: ReplyRoute, echoGuard: AmbientReplyEchoGuard, cancelsEcho: Bool) {
        self.engine = engine
        self.route = route
        self.echoGuard = echoGuard
        self.cancelsEcho = cancelsEcho
    }

    func attach() {
        #if os(macOS)
        route.echoAttachment?.revoke()
        route.echoAttachment = nil
        #endif
        guard let player = route.player else { return echoGuard.setRoutedThroughCapture(false) }
        player.route(through: engine)
        let routed = player.isRoutedThroughCapture
        #if os(macOS)
        if routed && !player.isOnAnotherCapture(than: engine) { route.echoAttachment = .init() }
        #endif
        echoGuard.setRoutedThroughCapture(Self.echoCancelled(cancelsEcho: cancelsEcho, routed: routed))
    }

    #if os(macOS)
    var echoAttachment: AmbientLiveEchoCapture.Revocation? {
        guard let player = route.player, player.isRoutedThroughCapture, !player.isOnAnotherCapture(than: engine)
        else { return nil }
        return route.echoAttachment
    }
    #endif

    /// Replies count as echo-cancelled only on a voice-processing engine that is actually playing them.
    nonisolated static func echoCancelled(cancelsEcho: Bool, routed: Bool) -> Bool { cancelsEcho && routed }

    /// A no-op once a newer run has attached: a quick off-on must not pull replies off the new engine.
    func detach() {
        if let player = route.player, player.isOnAnotherCapture(than: engine) { return }
        #if os(macOS)
        route.echoAttachment?.revoke()
        route.echoAttachment = nil
        #endif
        echoGuard.setRoutedThroughCapture(false)
        route.player?.route(through: nil)
    }

    /// The engine restarted after a stall (#443): a reply frozen on it is dropped so playback and masking move on.
    func engineRestarted() {
        route.player?.captureEngineRestarted(engine)
    }
}

/// Ambient capture whose buffers are silenced while the guard masks. With routing, replies move onto the capture
/// engine once it runs and move back when the stream ends for any reason.
final class EchoMaskedCapture: AudioCapturing {
    private let capture: any AudioCapturing
    private let echoGuard: AmbientReplyEchoGuard
    let routing: CaptureReplyRouting?
    @MainActor private var proactiveToken: UUID?

    init(capture: any AudioCapturing, echoGuard: AmbientReplyEchoGuard, routing: CaptureReplyRouting? = nil) {
        self.capture = capture
        self.echoGuard = echoGuard
        self.routing = routing
    }

    @MainActor
    func start() throws -> AsyncStream<AudioCaptureBuffer> {
        let source = try capture.start()
        echoGuard.ambientInput = capture as? AVAudioEngineCapture
        let captureToken = echoGuard.proactiveActivity.beginCapture()
        echoGuard.speechActivity.begin(captureToken)
        proactiveToken = captureToken
        routing?.attach()
        #if os(macOS)
        let input = capture as? AVAudioEngineCapture
        input?.bindLiveEcho()
        #endif
        let mode = routing.map { $0.cancelsEcho ? AmbientCaptureMode.voiceProcessing : .plain }
        echoGuard.beginMaskingReport(captureToken, mode: mode)
        let (stream, continuation) = AsyncStream<AudioCaptureBuffer>.makeStream(bufferingPolicy: .unbounded)
        let forward = forwardBuffers(source, through: continuation, captureToken: captureToken)
        let capture = capture
        // Only a consumer walking away stops the source; after a normal finish a late stop could end a newer run.
        continuation.onTermination = { @Sendable termination in
            guard case .cancelled = termination else { return }
            forward.cancel()
            Task { @MainActor in capture.stop() }
        }
        return stream
    }

    @MainActor
    private func forwardBuffers(
        _ source: AsyncStream<AudioCaptureBuffer>, through continuation: AsyncStream<AudioCaptureBuffer>.Continuation,
        captureToken: UUID
    ) -> Task<Void, Never> {
        #if os(macOS)
        let staging = (capture as? AVAudioEngineCapture)?.liveEcho.map(Self.echoStaging)
        #endif
        let routing = routing
        let echoGuard = echoGuard
        return Task.detached {
            #if os(macOS)
            var ingress = staging
            #endif
            for await buffer in source {
                guard Self.prepareForMasking(buffer, guard: echoGuard, capture: captureToken) else {
                    continuation.yield(buffer)
                    continue
                }
                #if os(macOS)
                if let forwarded = ingress?.maskAndStage(buffer, guard: echoGuard, capture: captureToken) {
                    continuation.yield(forwarded)
                    continue
                }
                #endif
                echoGuard.silenceIfMasking(buffer.pcmBuffer, capture: captureToken)
                continuation.yield(buffer)
            }
            #if os(macOS)
            if let ingress {
                ingress.finish()
                continuation.finish()
            }
            #endif
            echoGuard.proactiveActivity.endCapture(captureToken)
            echoGuard.speechActivity.end(captureToken)
            await echoGuard.endMaskingReport(captureToken)
            await routing?.detach()
            continuation.finish()
        }
    }

    @MainActor
    func stop() {
        if let proactiveToken {
            echoGuard.proactiveActivity.endCapture(proactiveToken)
            echoGuard.speechActivity.end(proactiveToken)
            echoGuard.endMaskingReport(proactiveToken)
        }
        proactiveToken = nil
        capture.stop()
        routing?.detach()
    }
}

private extension EchoMaskedCapture {
    static func prepareForMasking(
        _ buffer: AudioCaptureBuffer, guard echoGuard: AmbientReplyEchoGuard, capture: UUID
    ) -> Bool {
        #if os(macOS)
        // Preserve stream cadence without exposing these samples to activity, onset or AEC.
        if echoGuard.withholdForDictation(buffer.capturedAt) {
            AmbientReplyEchoGuard.silence(buffer.pcmBuffer)
            return false
        }
        #endif
        echoGuard.proactiveActivity.observe(buffer.pcmBuffer, capturedAt: buffer.capturedAt, capture: capture)
        echoGuard.observeSpeech(buffer, capture: capture)
        echoGuard.observeSegmentOnset(buffer.pcmBuffer)
        return true
    }

    #if os(macOS)
    @MainActor
    private static func echoStaging(_ owner: AmbientLiveEchoCapture) -> EchoStaging {
        let (stream, staging) = AsyncStream<AmbientLiveEchoCapture.Staged>.makeStream(
            bufferingPolicy: .bufferingNewest(AmbientLiveEchoCapture.stagingCapacity))
        owner.consume(stream)
        return EchoStaging(staging: staging, preference: owner.preference)
    }

    private struct EchoStaging: Sendable {
        let staging: AsyncStream<AmbientLiveEchoCapture.Staged>.Continuation
        let preference: MacAmbientEchoPreference
        private let budget = AmbientLiveEchoCapture.StagingBudget()
        private var reply: UInt64?
        private var permit = AmbientLiveEchoCapture.Revocation()

        init(staging: AsyncStream<AmbientLiveEchoCapture.Staged>.Continuation, preference: MacAmbientEchoPreference) {
            self.staging = staging
            self.preference = preference
        }

        func finish() {
            permit.revoke()
            staging.finish()
        }

        mutating func maskAndStage(_ buffer: AudioCaptureBuffer, guard echoGuard: AmbientReplyEchoGuard, capture: UUID)
            -> AudioCaptureBuffer? {
            guard let revision = preference.enabledRevision else { return nil }
            let decision = echoGuard.evaluateMask(capture: capture)
            if reply != decision.policy.reply {
                reply = decision.policy.reply
                permit = AmbientLiveEchoCapture.Revocation()
            }
            let selection = offer(buffer, decision: decision, revision: revision)
            if decision.reason != nil || !decision.current { AmbientReplyEchoGuard.silence(buffer.pcmBuffer) }
            return buffer.selecting(selection)
        }

        private func offer(_ buffer: AudioCaptureBuffer, decision: AmbientReplyEchoGuard.MaskDecision, revision: UInt64)
            -> AmbientLiveEchoCapture.Selection? {
            let eligible = decision.current && decision.reason == .plainCapture
                && decision.policy.enablement == revision
            let reservation = eligible && permit.isCurrent && buffer.echoSource != nil
                ? budget.reserve(Int(buffer.pcmBuffer.frameLength)) : nil
            let raw = reservation.flatMap { _ in buffer.echoStagingCopy() }
            if eligible && raw == nil { permit.revoke() }
            let selection = raw.map { buffer in
                AmbientLiveEchoCapture.Selection(capturedAt: buffer.capturedAt, permit: permit) { [preference] in
                    preference.enabledRevision == revision
                }
            }
            let item = AmbientLiveEchoCapture.Staged(source: buffer.echoSource, decision: decision, raw: raw,
                                                     selection: selection, reservation: reservation)
            if case .dropped(let dropped) = staging.yield(item) {
                dropped.selection?.invalidate()
                selection?.invalidate()
            }
            return selection
        }
    }
    #endif
}

private struct ReplySegmentOnsetTap: Sendable {
    let generation = UUID()
    let input: @Sendable () -> ReplySegmentOnsetInput
    let onOnset: @Sendable () -> Void
}

/// Opaque, content-free correlation token. Callers retain one per endpoint/connection generation and
/// create a fresh token on reconnect. The guard only compares tokens; it never logs or persists them.
public struct ReplySegmentAdmissionScope: Hashable, Sendable {
    private let token: UUID

    public init() { token = UUID() }
}

/// Fresh capture-time authorization. P4b2 owns opening/closing the played P4a window; nil is closed.
public struct ReplySegmentOnsetInput: Sendable {
    public let scope: ReplySegmentAdmissionScope
    public let window: Range<ContinuousClock.Instant>?
    public let ambientListening: Bool
    public let privacyOn: Bool
    public let settings: ReplySegmentSettings

    public init(
        scope: ReplySegmentAdmissionScope, window: Range<ContinuousClock.Instant>?,
        ambientListening: Bool, privacyOn: Bool,
        settings: ReplySegmentSettings = .init()
    ) {
        self.scope = scope
        self.window = window
        self.ambientListening = ambientListening
        self.privacyOn = privacyOn
        self.settings = settings
    }
}

/// Counts only, ordered <−60, [−60,−45), [−45,−35), [−35,−25), [−25,0] dBFS.
public struct ReplyOnsetHistogram: Sendable {
    public private(set) var counts = [UInt64](repeating: 0, count: 5)

    mutating func record(_ level: Double) {
        let bucket = level < -60 ? 0 : level < -45 ? 1 : level < -35 ? 2 : level < -25 ? 3 : 4
        counts[bucket] &+= 1
    }
}

public struct ReplyOnsetDiagnostics: Sendable {
    public fileprivate(set) var onsets: UInt64 = 0
    public fileprivate(set) var withoutAdmittedRequest: UInt64 = 0
    public fileprivate(set) var levels = ReplyOnsetHistogram()
    public fileprivate(set) var floors = ReplyOnsetHistogram()
}

/// Scalar detector state only: no PCM, transcripts, reply identities or pre-roll survive an analyse call.
private struct ReplyOnsetWindow {
    let scope: ReplySegmentAdmissionScope
    let range: Range<ContinuousClock.Instant>
    var lastEnd: ContinuousClock.Instant
    let sampleRate: Double
    var sustainedOnset: Duration = .milliseconds(300)
    var calibrationSamples = 0
    var calibrationEnergy = 0.0
    var sustainedSamples = 0
    var fired = false
}

/// Inert energy gate, v1 pending Mick. It never yields, unmasks, sends or advertises.
public final class ReplySegmentOnsetGate: Sendable {
    /// Overflow counts the oldest pending entry as missed, even before its five-second deadline.
    public static let maximumPendingAdmissions = 16

    private struct PendingAdmission {
        let scope: ReplySegmentAdmissionScope
        let deadline: ContinuousClock.Instant
    }

    private struct State {
        var window: ReplyOnsetWindow?
        var diagnostics = ReplyOnsetDiagnostics()
        // Only opaque tokens and deadlines, separate from disposable detection state. No audio or identities.
        var pending: [PendingAdmission] = []

        mutating func expire(at instant: ContinuousClock.Instant) {
            diagnostics.withoutAdmittedRequest &+= UInt64(pending.count { instant >= $0.deadline })
            pending.removeAll { instant >= $0.deadline }
        }
    }

    // Capture's fast path never shares the tap lock or takes the main actor.
    private let windowOpen = Mutex(false)
    var isWindowOpen: Bool { windowOpen.withLock { $0 } }
    private let state = Mutex(State())
    private let tail: Duration
    private let now: AmbientReplyEchoGuard.Now
    private static let calibrationDuration: Duration = .milliseconds(200)
    private static let calibration = calibrationDuration / .seconds(1)
    private static let margin = 6.0

    init(tail: Duration, now: @escaping AmbientReplyEchoGuard.Now) {
        self.tail = tail
        self.now = now
    }

    /// Enables capture-time input reads after the caller publishes a played pause window.
    public func openWindow() { windowOpen.withLock { $0 = true } }

    /// P4b2 must also call this on window close, without waiting for another capture buffer.
    public func closeWindow() {
        windowOpen.withLock { $0 = false }
        state.withLock { $0.window = nil }
    }

    fileprivate func canEndReplyTail(at instant: ContinuousClock.Instant, quietAt: ContinuousClock.Instant) -> Bool {
        state.withLock { state in
            guard let window = state.window, instant <= window.range.upperBound else { return false }
            let tailEnd = max(quietAt, window.range.lowerBound.advanced(by: tail))
            let deadline = tailEnd.advanced(by: Self.calibrationDuration).advanced(by: window.sustainedOnset)
            return instant >= deadline
        }
    }

    public var diagnostics: ReplyOnsetDiagnostics {
        let instant = now()
        return state.withLock { state in
            state.expire(at: instant)
            return state.diagnostics
        }
    }

    /// P4b2 supplies a genuinely admitted ambient request, not a capture/transcription attempt.
    /// Satisfies only the oldest pending onset in this scope, before its five-second deadline.
    /// Unmatched admissions are a no-op; callers must reuse the capture-time endpoint/connection token.
    public func ambientRequestAdmitted(in scope: ReplySegmentAdmissionScope) {
        let instant = now()
        state.withLock { state in
            state.expire(at: instant)
            if let index = state.pending.firstIndex(where: { $0.scope == scope }) {
                state.pending.remove(at: index)
            }
        }
    }

    func analyse(_ buffer: AVAudioPCMBuffer, input: ReplySegmentOnsetInput) -> Bool {
        let instant = now()
        return state.withLock { state in
            state.expire(at: instant)
            guard input.ambientListening, !input.privacyOn, let range = input.window,
                  instant > range.lowerBound, instant <= range.upperBound,
                  buffer.frameLength > 0, buffer.format.sampleRate > 0 else {
                state.window = nil
                return false
            }
            let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
            let start = instant.advanced(by: .seconds(-seconds))
            var window = state.window ?? ReplyOnsetWindow(
                scope: input.scope, range: range, lastEnd: max(start, range.lowerBound),
                sampleRate: buffer.format.sampleRate
            )
            if window.scope != input.scope || window.range != range || window.sampleRate != buffer.format.sampleRate {
                window = ReplyOnsetWindow(
                    scope: input.scope, range: range, lastEnd: max(start, range.lowerBound),
                    sampleRate: buffer.format.sampleRate
                )
            }
            window.sustainedOnset = .seconds(input.settings.sustainedOnset)
            let fired = consume(buffer, end: instant, window: &window, state: &state, settings: input.settings)
            state.window = window
            return fired
        }
    }
}

private extension ReplySegmentOnsetGate {
    private func consume(
        _ buffer: AVAudioPCMBuffer, end: ContinuousClock.Instant, window: inout ReplyOnsetWindow,
        state: inout State, settings: ReplySegmentSettings
    ) -> Bool {
        let rate = buffer.format.sampleRate
        let start = end.advanced(by: .seconds(-Double(buffer.frameLength) / rate))
        let eligible = max(window.lastEnd, window.range.lowerBound.advanced(by: tail))
        var first = max(0, Int(ceil(Double(start.duration(to: eligible) / .seconds(1)) * rate - 0.000001)))
        let count = Int(buffer.frameLength)
        guard first < count, !window.fired else { return false }
        if start > window.lastEnd.advanced(by: .seconds(1 / rate)) {
            window.sustainedSamples = 0
            // Missing capture during calibration cannot stand in for measured floor audio.
            if window.calibrationSamples < Int(ceil(Self.calibration * rate)) {
                window.calibrationSamples = 0
                window.calibrationEnergy = 0
            }
        }
        window.lastEnd = end
        guard calibrate(buffer, first: &first, window: &window, diagnostics: &state.diagnostics) else {
            window.sustainedSamples = 0
            return false
        }
        return detect(buffer, first: first, window: &window, state: &state, settings: settings)
    }

    /// At most 10 ms per RMS interval (shorter at buffer edges); only consecutive qualifying samples count.
    private func detect(
        _ buffer: AVAudioPCMBuffer, first: Int, window: inout ReplyOnsetWindow,
        state: inout State, settings: ReplySegmentSettings
    ) -> Bool {
        let interval = max(1, Int((window.sampleRate * 0.01).rounded(.down)))
        let required = Int(ceil(settings.sustainedOnset * window.sampleRate))
        let floor = Self.dbfs(window.calibrationEnergy / Double(window.calibrationSamples))
        var first = first
        while first < Int(buffer.frameLength) {
            let last = min(first + interval, Int(buffer.frameLength))
            if let power = Self.power(buffer, frames: first..<last) {
                let level = Self.dbfs(power)
                state.diagnostics.levels.record(level)
                if level + 0.000001 >= max(settings.onsetThresholdDBFS, floor + Self.margin) {
                    window.sustainedSamples += last - first
                } else {
                    window.sustainedSamples = 0
                }
            } else {
                window.sustainedSamples = 0
            }
            if window.sustainedSamples >= required { return recordOnset(window: &window, state: &state) }
            first = last
        }
        return false
    }

    private func recordOnset(window: inout ReplyOnsetWindow, state: inout State) -> Bool {
        window.fired = true
        state.diagnostics.onsets &+= 1
        if state.pending.count == Self.maximumPendingAdmissions {
            state.pending.removeFirst()
            state.diagnostics.withoutAdmittedRequest &+= 1
        }
        state.pending.append(PendingAdmission(scope: window.scope, deadline: window.lastEnd.advanced(by: .seconds(5))))
        return true
    }

    func calibrate(
        _ buffer: AVAudioPCMBuffer, first: inout Int, window: inout ReplyOnsetWindow,
        diagnostics: inout ReplyOnsetDiagnostics
    ) -> Bool {
        let required = Int(ceil(Self.calibration * window.sampleRate))
        guard window.calibrationSamples < required else { return true }
        let last = min(Int(buffer.frameLength), first + required - window.calibrationSamples)
        guard let power = Self.power(buffer, frames: first..<last) else {
            window.calibrationSamples = 0
            window.calibrationEnergy = 0
            return false
        }
        window.calibrationEnergy += power * Double(last - first)
        window.calibrationSamples += last - first
        first = last
        guard window.calibrationSamples >= required else { return false }
        diagnostics.floors.record(Self.dbfs(window.calibrationEnergy / Double(window.calibrationSamples)))
        return true
    }

    static func dbfs(_ power: Double) -> Double { power > 0 ? 10 * log10(power) : -.infinity }
}

extension ReplySegmentOnsetGate {
    /// Normalized RMS power, including every channel. Unsupported or nonfinite PCM fails closed.
    static func power(_ buffer: AVAudioPCMBuffer, frames: Range<Int>) -> Double? {
        guard !frames.isEmpty else { return nil }
        var sum = 0.0
        var samples = 0
        for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = channel.mData else { return nil }
            let channels = Int(channel.mNumberChannels)
            for index in (frames.lowerBound * channels)..<(frames.upperBound * channels) {
                guard let value = sample(data, index: index, format: buffer.format.commonFormat),
                      value.isFinite else { return nil }
                sum += min(1, value * value)
                samples += 1
            }
        }
        return samples > 0 ? sum / Double(samples) : nil
    }

    private static func sample(_ data: UnsafeMutableRawPointer, index: Int, format: AVAudioCommonFormat) -> Double? {
        switch format {
        case .pcmFormatFloat32: return Double(data.assumingMemoryBound(to: Float.self)[index])
        case .pcmFormatFloat64: return data.assumingMemoryBound(to: Double.self)[index]
        case .pcmFormatInt16: return Double(data.assumingMemoryBound(to: Int16.self)[index]) / 32_768
        case .pcmFormatInt32: return Double(data.assumingMemoryBound(to: Int32.self)[index]) / 2_147_483_648
        default: return nil
        }
    }
}
