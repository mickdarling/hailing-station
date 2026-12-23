// Reply routing through the capture engine (#269) stays beside the guard/player it changes, within the four-file budget.
// swiftlint:disable file_length
import AVFoundation
import Dispatch
public import HailProtocol

public enum ReplyAudioPlayerError: Error, Equatable, Sendable {
    case unsupportedFormat
    case invalidBuffer
}

extension PCM16AudioPlayer: CaptureRoutedReplies {}
extension PCM16AudioPlayer: PlayoutGapReporting {}
extension PCM16AudioPlayer: ReplyCatchUpReporting {}
extension PCM16AudioPlayer: ReplySegmentDiscardReporting {}
extension PCM16AudioPlayer: ReplySegmentPauseEnding {}

/// AVAudioEngine renderer for the raw signed 16-bit, mono stream produced by the current vbsay bridge.
@MainActor
public final class PCM16AudioPlayer: ReplyAudioPlaying {
    private let rendering: ReplyAudioResourceOwner
    private let sourceFormat: AVAudioFormat
    private let idleStop: ReplyEngineIdleStop
    private let activationOverride: (@MainActor () throws -> Void)?
    private var controllerHasQueuedReply = false
    private var pendingBuffers = 0
    private var pausedForIdleStop = false
    fileprivate var gapMeter = PlayoutGapMeter()
    /// What is queued, and whether a stalled reply is held until it catches up (#825, `ReplyPlayoutBuffer`).
    fileprivate var playout = ReplyPlayoutBuffer()
    /// Bumped whenever the queue is dropped, so completions of buffers from before never count as played.
    fileprivate var playoutGeneration: UInt = 0
    /// Audio queued while holding, not yet handed to the gap meter: the stall is measured when it plays on.
    fileprivate var heldDuration: Duration = .zero
    private var segmentPaused = false
    private var segmentScheduled = false
    // Keep each scheduled final in playout order, even if another schedule follows replaceQueue.
    private var pendingFinals: [(id: UUID, finish: @MainActor @Sendable () -> Void)] = []
    var onSegmentDiscarded: (@MainActor () -> Void)?
    public var onCatchingUpChanged: (@MainActor (Bool) -> Void)?
    public var isCatchingUp: Bool { playout.isCatchingUp }

    public convenience init(idleGrace: Duration = .milliseconds(2_500)) {
        let resource = PCM16RenderingResources()
        self.init(retiring: resource, idleStop: ReplyEngineIdleStop(grace: idleGrace))
        // The mixer owns conversion from the player format to the current hardware route.
        resource.connect(format: sourceFormat)
    }

    /// Engine-free rendering and session seams for lifecycle verification.
    init(
        retiring resource: ReplyAudioRenderingResource,
        idleStop: ReplyEngineIdleStop = ReplyEngineIdleStop(grace: .milliseconds(2_500)),
        activate: (@MainActor () throws -> Void)? = nil
    ) {
        rendering = ReplyAudioResourceOwner(resource)
        guard let sourceFormat = PCM16BufferConverter.sourceFormat() else {
            preconditionFailure("Hailing Station PCM playback format is unavailable")
        }
        self.sourceFormat = sourceFormat
        self.idleStop = idleStop
        activationOverride = activate
    }

    public func schedule(_ payload: AudioPayload, onPlayed: (@MainActor @Sendable () -> Void)?) throws {
        let buffers = try PCM16PlaybackBuffers.forPayload(payload)
        segmentPaused = false
        let wasPlaying = graph.isPlaying && graph.isRunning
        try prepare()
        segmentScheduled = payload.isSegmentEnd
        schedule(buffers, onPlayed: frameCompletion(for: payload, onPlayed: onPlayed),
                 segmentEnd: payload.isSegmentEnd, final: payload.isFinal)
        let wasCatchingUp = playout.isCatchingUp
        guard playout.queued(buffers.map { Self.duration(of: [$0]) }, payload: payload) else {
            heldDuration += Self.duration(of: buffers) // Held: a stalled reply plays on once it catches up (#825).
            return
        }
        // New audio plays the node even after a pause the controller never resumed (a reply arriving while paused),
        // or after the system stopped it (an interruption): neither stretch was heard as a gap. Playing on after a
        // stall is neither: the stall was heard, and the meter counts it.
        if !wasPlaying, !wasCatchingUp { gapMeter.restarted(at: .now) }
        gapMeter.scheduled(
            heldDuration + Self.duration(of: buffers), at: .now, startsReply: payload.sequence == 0,
            endsReply: payload.isFinal
        )
        heldDuration = .zero
        if !graph.isPlaying { graph.play() }
        if wasCatchingUp { onCatchingUpChanged?(false) }
    }

    public func pause() {
        pausedForIdleStop = pendingBuffers > 0 || controllerHasQueuedReply
        if pausedForIdleStop { idleStop.cancel() }
        graph.pause()
        gapMeter.paused(at: .now)
        armIdleStopIfDrained()
    }

    public func cancel() {
        pausedForIdleStop = false
        dropPlayout()
        graph.clearNode(reset: true)
        gapMeter.cleared()
        armIdleStopIfDrained()
    }

    public func resume() throws {
        guard !segmentPaused else { return } // A user/capture resume cannot shorten the segment window.
        try prepare()
        defer { armIdleStopIfDrained() }
        gapMeter.resumed(at: .now)
        guard !playout.isCatchingUp else { return } // Still catching up: it plays on when enough is queued (#825).
        graph.play()
    }

    public func takePlayoutGaps() -> PlayoutGapMeter.Gaps { gapMeter.take() }

    private static func duration(of buffers: [AVAudioPCMBuffer]) -> Duration {
        buffers.reduce(.zero) { total, buffer in
            total + .seconds(Double(buffer.frameLength) / buffer.format.sampleRate)
        }
    }

    public func setMuted(_ muted: Bool) {
        graph.volume = muted ? 0 : 1
        gapMeter.muteChanged(muted, at: .now)
    }

    public func replaceQueue(
        with payloads: [AudioPayload], onPlayed: (@MainActor @Sendable () -> Void)?
    ) throws {
        dropPlayout()
        graph.clearNode(reset: true)
        gapMeter.cleared()
        try prepare()
        defer { armIdleStopIfDrained() }
        for (index, payload) in payloads.enumerated() {
            let completion = index == payloads.indices.last ? onPlayed : nil
            let buffers = try PCM16PlaybackBuffers.forPayload(payload)
            schedule(buffers, onPlayed: completion, final: index == payloads.indices.last)
            _ = playout.queued(buffers.map { Self.duration(of: [$0]) }, startsReply: index == 0,
                               endsReply: payload.isFinal)
            gapMeter.scheduled(
                Self.duration(of: buffers), at: .now, startsReply: index == 0, endsReply: payload.isFinal
            )
        }
        graph.play()
    }

    private func prepare() throws {
        idleStop.cancel()
        pausedForIdleStop = false
        // A capture engine the system stopped underneath us is never restarted here: that would reopen the mic.
        if !graph.isStandalone, !graph.isRunning { route(through: nil) }
        // On a running capture engine the session is already play-and-record and active (capture set it up).
        // Re-applying the category or activation from the background made the first background reply fail
        // with `playback_failed` on device (#282), so leave the session to its owner.
        if !graph.isStandalone { return }
        do {
            if let activationOverride { try activationOverride() } else { try activateAudioSession() }
            if !graph.isRunning {
                // A route format change can stop the standalone engine with scheduled buffers still
                // counted and the node reporting play. Retire that queue before admitting new samples.
                if pendingBuffers > 0 {
                    dropPlayout(flushingRoute: true)
                    graph.clearNode(reset: false)
                    gapMeter.cleared()
                }
                try graph.start()
            }
        } catch {
            armIdleStopIfDrained()
            throw error
        }
    }

    private func activateAudioSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // A mixable session is the background keepalive's (#352): play within it. A play-and-record category would
        // interrupt other apps' audio, and iOS refuses that activation in the background.
        let options = session.categoryOptions
        if !options.contains(.mixWithOthers),
           session.category != .playAndRecord || !options.contains(.allowBluetoothA2DP) {
            // The shared category can be replaced between replies. Preserve a valid picker route and
            // recover the owner's saved headset policy when rebuilding after a reset.
            try AudioOutputSessionRouting.configure(
                session, allowsBluetoothHFP: AudioInputPreferences.saved().allowsBluetoothHFP
            )
        }
        try session.setActive(true)
        #endif
    }
}

extension PCM16AudioPlayer {
    /// Every buffer reports when it has played, so a queue that runs dry mid-reply is seen (#825).
    private func schedule(
        _ buffers: [AVAudioPCMBuffer], onPlayed: (@MainActor @Sendable () -> Void)?,
        segmentEnd: Bool = false, final: Bool = false
    ) {
        let finalID = final && onPlayed != nil ? UUID() : nil
        if let finalID, let onPlayed { pendingFinals.append((finalID, onPlayed)) }
        pendingBuffers += buffers.count
        for (index, buffer) in buffers.enumerated() {
            let last = index == buffers.indices.last
            let finished = last ? onPlayed : nil
            let (duration, generation) = (Self.duration(of: [buffer]), playoutGeneration)
            graph.schedule(buffer) { [weak self] in
                guard let self else { return }
                // A flushed marker never opens a voice window. The route flush owns discarded finals.
                if last && (segmentEnd || final) && generation != playoutGeneration { return }
                if last, let finalID {
                    guard let index = pendingFinals.firstIndex(where: { $0.id == finalID }) else { return }
                    pendingFinals.remove(at: index)
                }
                if generation == playoutGeneration { pendingBuffers -= 1 }
                bufferPlayed(duration, generation: generation, segmentEnd: segmentEnd && last)
                finished?()
                if generation == playoutGeneration { armIdleStopIfDrained() }
            }
        }
    }

    /// Moves playback onto a capture engine, dropping queued buffers as before.
    func route(through capture: AVAudioEngine?) {
        guard !graph.hasEngine(capture) else {
            armIdleStopIfDrained()
            return
        }
        idleStop.cancel()
        dropPlayout(flushingRoute: true)
        graph.clearNode(reset: false)
        gapMeter.cleared()
        graph.route(through: capture, format: sourceFormat)
        armIdleStopIfDrained()
    }

    /// Stop a reply frozen on a capture engine so its normal completion advances the FIFO (#443).
    func captureEngineRestarted(_ capture: AVAudioEngine) {
        guard graph.hasEngine(capture) else { return }
        dropPlayout(flushingRoute: true)
        graph.clearNode(reset: false)
        gapMeter.cleared()
    }

    var isRoutedThroughCapture: Bool { !graph.isStandalone && graph.isRunning }
    func isOnAnotherCapture(than capture: AVAudioEngine) -> Bool {
        !graph.isStandalone && !graph.hasEngine(capture)
    }

    func updateQueuedReply(_ queued: Bool) {
        guard controllerHasQueuedReply != queued else { return }
        controllerHasQueuedReply = queued
        if queued { idleStop.cancel() } else { armIdleStopIfDrained() }
    }

    private func armIdleStopIfDrained() {
        guard canStopIdleEngine else { return }
        idleStop.arm { [weak self] in
            guard let self, canStopIdleEngine else { return }
            graph.stopIdle()
        }
    }

    private var canStopIdleEngine: Bool {
        graph.isStandalone && graph.isRunning && pendingBuffers == 0 && !controllerHasQueuedReply &&
            !pausedForIdleStop && !segmentPaused && !playout.isCatchingUp
    }
}

/// Smooth stall recovery (#825): the player holds a reply whose queue ran dry until it catches up.
extension PCM16AudioPlayer {
    /// Ordinary first-frame callbacks report rendered audio. Capture the generation after prepare() has chosen
    /// the engine. Segment markers already check it before pausing, and finals advance the queue even on a flush.
    func frameCompletion(
        for payload: AudioPayload, onPlayed: (@MainActor @Sendable () -> Void)?
    ) -> (@MainActor @Sendable () -> Void)? {
        guard payload.sequence == 0, !payload.isFinal, !payload.isSegmentEnd, let onPlayed else { return onPlayed }
        let generation = playoutGeneration
        return { [weak self] in
            if self?.playoutGeneration == generation { onPlayed() }
        }
    }

    func endSegmentPause(at deadline: ContinuousClock.Instant, waitingForAudio: Bool, held: Bool) {
        guard segmentPaused else { return }
        segmentPaused = false
        guard !held else { return } // User/capture/interruption holds remain authoritative.
        let catchingUp = playout.endSegmentPause(at: deadline, waitingForAudio: waitingForAudio, gapMeter: &gapMeter)
        if catchingUp { onCatchingUpChanged?(true) }
        if !catchingUp, graph.isRunning { graph.play() }
    }

    /// One buffer finished playing. A queue run dry before the reply's final audio holds playback, rather than
    /// letting each late frame play the moment it lands, which is the stutter.
    fileprivate func bufferPlayed(_ duration: Duration, generation: UInt, segmentEnd: Bool) {
        guard generation == playoutGeneration else { return }
        let catchingUp = playout.played(duration, segmentEnd: segmentEnd)
        if segmentEnd {
            segmentScheduled = false
            playoutGeneration &+= 1 // Discard any earlier buffer callbacks still waiting on the main actor.
            pendingBuffers = 0
            segmentPaused = true
            graph.pause()
            gapMeter.paused(at: .now)
            return
        }
        guard catchingUp else { return }
        graph.pause()
        onCatchingUpChanged?(true)
    }

    /// The queue is dropped: completions from before never count, and nothing is held.
    func dropPlayout(flushingRoute: Bool = false) {
        // A detached node may never call dataPlayedBack. Settle its FIFO turns after the graph change,
        // never re-entering schedule here. Stop and Replay invalidate their own controller generations.
        if flushingRoute, !pendingFinals.isEmpty {
            Task { @MainActor [pendingFinals] in
                for pending in pendingFinals { pending.finish() }
            }
        }
        pendingFinals.removeAll()
        let discardedSegment = segmentScheduled
        segmentScheduled = false
        let wasCatchingUp = playout.isCatchingUp
        playout.cleared()
        playoutGeneration &+= 1
        pendingBuffers = 0
        heldDuration = .zero
        segmentPaused = false
        if wasCatchingUp { onCatchingUpChanged?(false) }
        if discardedSegment { onSegmentDiscarded?() }
    }
}

/// Route activation needs a short quiet lead-in before the first speech sample, and the final
/// sample needs output headroom before playback completion can release the reply. Padding only
/// utterance boundaries avoids adding a gap at every streamed chunk.
enum PCM16PlaybackBuffers {
    static let boundaryFrames: AVAudioFrameCount = 2_400 // 100 ms at the player format's 24 kHz.

    static func forPayload(_ payload: AudioPayload) throws -> [AVAudioPCMBuffer] {
        let speech = try PCM16BufferConverter.buffer(payload)
        var buffers: [AVAudioPCMBuffer] = []
        if payload.sequence == 0 { buffers.append(try silence(in: speech.format)) }
        buffers.append(speech)
        if payload.isFinal { buffers.append(try silence(in: speech.format)) }
        return buffers
    }

    private static func silence(in format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: boundaryFrames),
              let samples = buffer.floatChannelData?.pointee else {
            throw ReplyAudioPlayerError.invalidBuffer
        }
        for index in 0..<Int(boundaryFrames) { samples[index] = 0 }
        buffer.frameLength = boundaryFrames
        return buffer
    }
}

/// Pure payload conversion kept separate from the hardware-owning player so unit tests never
/// instantiate AVAudioEngine. The player and every returned buffer share this explicit format.
enum PCM16BufferConverter {
    static let sourceSampleRate = 24_000.0

    static func sourceFormat() -> AVAudioFormat? {
        AVAudioFormat(standardFormatWithSampleRate: sourceSampleRate, channels: 1)
    }

    static func buffer(_ payload: AudioPayload) throws -> AVAudioPCMBuffer {
        guard payload.codec == .pcm16, payload.channels == 1,
              !payload.bytes.isEmpty,
              payload.bytes.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            throw ReplyAudioPlayerError.unsupportedFormat
        }
        let count = payload.bytes.count / MemoryLayout<Int16>.size
        guard count <= Int(AVAudioFrameCount.max),
              let inputFormat = AVAudioFormat(
                  commonFormat: .pcmFormatInt16, sampleRate: Double(payload.sampleRate),
                  channels: 1, interleaved: false
              ),
              let input = AVAudioPCMBuffer(
                  pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count)
              ),
              let destination = input.int16ChannelData?.pointee else {
            throw ReplyAudioPlayerError.invalidBuffer
        }
        payload.bytes.withUnsafeBytes { raw in
            let source = raw.bindMemory(to: UInt8.self)
            for index in 0..<count {
                let offset = index * MemoryLayout<Int16>.size
                let bits = UInt16(source[offset]) | UInt16(source[offset + 1]) << 8
                destination[index] = Int16(bitPattern: bits)
            }
        }
        input.frameLength = AVAudioFrameCount(count)
        guard let sourceFormat = sourceFormat() else { throw ReplyAudioPlayerError.invalidBuffer }
        return try convert(input, to: sourceFormat)
    }

    private static func convert(
        _ input: AVAudioPCMBuffer, to sourceFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        guard let converter = AVAudioConverter(from: input.format, to: sourceFormat) else {
            throw ReplyAudioPlayerError.unsupportedFormat
        }
        let ratio = sourceFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: capacity) else {
            throw ReplyAudioPlayerError.invalidBuffer
        }
        let converterInput = ConverterInput(input)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            guard !converterInput.wasSupplied else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            converterInput.wasSupplied = true
            inputStatus.pointee = .haveData
            return converterInput.buffer
        }
        guard status != .error, conversionError == nil, output.frameLength > 0 else {
            throw ReplyAudioPlayerError.invalidBuffer
        }
        return output
    }
}

// Segment-aware accounting is pure so synthetic tests need no audio engine.
extension ReplyPlayoutBuffer {
    mutating func endSegmentPause(
        at deadline: ContinuousClock.Instant, waitingForAudio: Bool, gapMeter: inout PlayoutGapMeter
    ) -> Bool {
        gapMeter.resumed(at: deadline)
        guard waitingForAudio else { return false }
        // At the deadline the empty queue is a genuine underrun, just like a normal buffer running dry.
        _ = queued([.zero], startsReply: false, endsReply: false)
        return played(.zero)
    }

    mutating func queued(_ durations: [Duration], payload: AudioPayload) -> Bool {
        // A short segment tail must release an existing catch-up hold: the controller cannot queue
        // the next segment until this one plays. It is a batch boundary, not a completed reply.
        queued(durations, startsReply: payload.sequence == 0, endsReply: payload.isFinal || payload.isSegmentEnd)
    }

    mutating func played(_ duration: Duration, segmentEnd: Bool) -> Bool {
        guard segmentEnd else { return played(duration) }
        // Nothing past a marker is queued. Preserve the policy: planned silence is neither a stall
        // nor a clean whole reply, and will not train the adaptive buffer in either direction.
        cleared()
        return false
    }
}

extension PCM16AudioPlayer {
    private var graph: any PCM16PlaybackGraph {
        guard let graph = rendering.value as? any PCM16PlaybackGraph else {
            preconditionFailure("Unexpected reply rendering resource")
        }
        return graph
    }
}

protocol PCM16PlaybackGraph: AnyObject {
    @MainActor var isStandalone: Bool { get }
    @MainActor var isRunning: Bool { get }
    @MainActor var isPlaying: Bool { get }
    @MainActor var volume: Float { get set }
    @MainActor func start() throws
    @MainActor func stopIdle()
    @MainActor func play()
    @MainActor func pause()
    @MainActor func clearNode(reset: Bool)
    @MainActor func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @MainActor @Sendable () -> Void)
    @MainActor func hasEngine(_ capture: AVAudioEngine?) -> Bool
    @MainActor func route(through capture: AVAudioEngine?, format: AVAudioFormat)
}

/// One retirement lane: route-change teardown must never contend with SwiftUI's main-thread graph updates.
private let replyEngineRetirementQueue = DispatchQueue(label: "hailing.reply-engine-retire", qos: .utility)

/// Concrete ownership boundary, also usable by engine-free retirement probes. Access is exclusive to the player
/// until retirement; stop and final release belong exclusively to the serial retirement queue afterwards.
class ReplyAudioRenderingResource {
    func stop() {}
}

private final class PCM16RenderingResources: ReplyAudioRenderingResource, PCM16PlaybackGraph {
    let ownEngine: AVAudioEngine
    var engine: AVAudioEngine
    let node = AVAudioPlayerNode()

    override init() {
        let engine = AVAudioEngine()
        ownEngine = engine
        self.engine = engine
        super.init()
    }
    @MainActor func connect(format: AVAudioFormat) {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    @MainActor var isStandalone: Bool { engine === ownEngine }
    @MainActor var isRunning: Bool { engine.isRunning }
    @MainActor var isPlaying: Bool { node.isPlaying }
    @MainActor var volume: Float {
        get { node.volume }
        set { node.volume = newValue }
    }
    @MainActor func start() throws { try engine.start() }
    @MainActor func stopIdle() {
        node.stop()
        ownEngine.stop()
    }
    @MainActor func play() { node.play() }
    @MainActor func pause() { node.pause() }
    @MainActor func clearNode(reset: Bool) {
        node.stop()
        if reset { node.reset() }
    }

    @MainActor func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @MainActor @Sendable () -> Void) {
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in played() }
        }
    }

    @MainActor func hasEngine(_ capture: AVAudioEngine?) -> Bool { engine === (capture ?? ownEngine) }
    @MainActor func route(through capture: AVAudioEngine?, format: AVAudioFormat) {
        engine.detach(node)
        if isStandalone { ownEngine.stop() }
        engine = capture ?? ownEngine
        connect(format: format)
    }

    override func stop() { ownEngine.stop() } // Never stop a borrowed capture engine.
}

/// This nonisolated, nongeneric owner avoids the Swift 6.3.3 optimized isolated-deinit compiler crash.
final class ReplyAudioResourceOwner {
    private var resource: ReplyAudioRenderingResource?

    var value: ReplyAudioRenderingResource {
        guard let resource else { preconditionFailure("Reply resource already retired") }
        return resource
    }

    init(_ resource: ReplyAudioRenderingResource) { self.resource = resource }

    deinit {
        let retired = RetiredReplyAudioResource(taking: &resource)
        replyEngineRetirementQueue.async { retired.dispose() }
    }
}

/// Unchecked Sendable covers a single ownership transfer, never shared access. The call boundary ends all
/// temporary strong references before enqueueing, even if the retirement queue starts immediately.
private struct RetiredReplyAudioResource: @unchecked Sendable {
    private let reference: Unmanaged<ReplyAudioRenderingResource>

    @inline(never)
    init(taking resource: inout ReplyAudioRenderingResource?) {
        guard let owned = resource else { preconditionFailure("Reply resource already retired") }
        reference = Unmanaged.passRetained(owned)
        resource = nil
    }

    func dispose() {
        let resource = reference.takeRetainedValue()
        resource.stop()
    }
}
