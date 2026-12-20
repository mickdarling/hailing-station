public import AVFAudio
import Dispatch
public import Foundation
public import HailProtocol
public import Observation

// swiftlint:disable file_length
/// Wire shape for ambient microphone audio (#203): signed 16-bit little-endian, 16 kHz, mono, interleaved,
/// sent as 100 ms segments over the existing `.audio` frame. Audio bytes are never logged.
public enum AmbientAudioFormat {
    public static let sampleRate = 16_000
    public static let channels = 1
    /// 100 ms: 1,600 frames x 2 bytes.
    public static let chunkBytes = sampleRate / 10 * 2 * channels
    /// The host gate's raw per-segment ceiling (#205); segments are far below it.
    public static let maxSegmentBytes = 8 * 1_024
    /// Pending segments allowed before the oldest is dropped: one second of audio.
    public static let maxBacklogChunks = 10
    /// Source audio allowed to wait for conversion, measured from each buffer's frames and rate; oldest dropped.
    public static let maxPendingCaptureSeconds = 1.0

    public static func outputFormat() -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)
    }
}

public enum AmbientAudioError: Error, Equatable, Sendable {
    case unsupportedFormat
    case conversionFailed
}

/// Converts arbitrary microphone buffers to the ambient wire format and slices them into fixed segments.
/// Confined to the single pump task that owns it; the converter is rebuilt when the input route's format changes.
struct AmbientAudioEncoder {
    let streamID: UUID
    /// True for a stream opened by an automatic restart (#373): its first segment says `resume`, so the host never
    /// lets it take listening back from a device someone moved to.
    let isResume: Bool
    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private(set) var outputBuffer: AVAudioPCMBuffer?
    private var pending = Data()
    /// The newest full segment, held until another follows or the stream ends, so `final: true` always rides
    /// on audio: the host gate (#205) refuses empty segments.
    private var held: Data?
    private(set) var nextSequence = 0

    init(streamID: UUID, isResume: Bool = false) throws {
        guard let format = AmbientAudioFormat.outputFormat() else { throw AmbientAudioError.unsupportedFormat }
        self.streamID = streamID
        self.isResume = isResume
        outputFormat = format
    }

    /// Returns the segments the buffer completes, one segment behind. A partial tail waits for the next buffer.
    mutating func encode(_ buffer: AVAudioPCMBuffer) throws -> [AudioPayload] {
        if let converter, converter.inputFormat != buffer.format { try flushConverter() }
        if converter == nil {
            guard let created = AVAudioConverter(from: buffer.format, to: outputFormat) else {
                throw AmbientAudioError.unsupportedFormat
            }
            created.downmix = true
            converter = created
        }
        guard let converter, buffer.frameLength > 0 else { return [] }
        let input = ConverterInput(buffer)
        let ratio = outputFormat.sampleRate / max(buffer.format.sampleRate, 1)
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        pending.append(try run(converter, capacity: capacity) { _, status in
            status.pointee = input.wasSupplied ? .noDataNow : .haveData
            defer { input.wasSupplied = true }
            return input.wasSupplied ? nil : input.buffer
        })
        return takeSegments(includingTail: false)
    }

    /// Flushes converter latency and returns the remaining segments; the last carries `final: true`. A stream
    /// that never produced audio returns none.
    mutating func finish() throws -> [AudioPayload] {
        try flushConverter()
        return takeSegments(includingTail: true)
    }

    private mutating func flushConverter() throws {
        guard let converter else { return }
        self.converter = nil
        pending.append(try run(converter, capacity: 1_024) { _, status in
            status.pointee = .endOfStream
            return nil
        })
    }

    /// Ends a stream whose remaining audio could not be converted: the held segment becomes the final one.
    mutating func abandon() -> [AudioPayload] {
        pending = Data()
        return takeSegments(includingTail: true)
    }

    private mutating func takeSegments(includingTail: Bool) -> [AudioPayload] {
        var segments: [AudioPayload] = []
        let size = AmbientAudioFormat.chunkBytes
        while pending.count >= size || (includingTail && !pending.isEmpty) {
            let bytes = Data(pending.prefix(size))
            pending.removeFirst(bytes.count)
            if let previous = held { segments.append(payload(previous, isFinal: false)) }
            held = bytes
        }
        if includingTail, let last = held {
            segments.append(payload(last, isFinal: true))
            held = nil
        }
        return segments
    }

    private mutating func payload(_ bytes: Data, isFinal: Bool) -> AudioPayload {
        defer { nextSequence += 1 }
        return AudioPayload(
            codec: .pcm16, sampleRate: AmbientAudioFormat.sampleRate, channels: AmbientAudioFormat.channels,
            sequence: nextSequence, streamID: streamID, isFinal: isFinal, bytes: bytes,
            isResume: isResume && nextSequence == 0
        )
    }

    private mutating func run(
        _ converter: AVAudioConverter, capacity: AVAudioFrameCount, input: @escaping AVAudioConverterInputBlock
    ) throws -> Data {
        // Keep the exact requested capacity because it also bounds converter pulls.
        if outputBuffer?.format != outputFormat || outputBuffer?.frameCapacity != capacity {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        }
        guard let buffer = outputBuffer else { throw AmbientAudioError.conversionFailed }
        var output = Data()
        while true {
            buffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error, withInputFrom: input)
            if status == .error || error != nil { throw AmbientAudioError.conversionFailed }
            if buffer.frameLength > 0, let samples = buffer.int16ChannelData {
                output.append(Data(bytes: samples[0], count: Int(buffer.frameLength) * MemoryLayout<Int16>.size))
            }
            guard status == .haveData, buffer.frameLength > 0 else { return output }
        }
    }
}

/// Serial sender with a bounded backlog. When more than `maxPending` segments wait behind a slow socket, the
/// oldest interior audio is dropped. The opener carries the stream identity and sole resume flag. Losing
/// it would turn a harmless sequence gap into a terminal local sequence error before the host saw the start.
actor AmbientAudioSendQueue {
    typealias Send = @Sendable (AudioPayload) async throws -> Void
    typealias FailureHandler = @Sendable (AmbientAudioSendQueue, any Error) async -> Void

    private let send: Send
    private let onFailure: FailureHandler
    private let maxPending: Int
    private var pending: [AudioPayload] = []
    private var draining = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var droppedCount = 0
    private var sendFailure: (any Error)?
    private let admission: AmbientSendAdmission?
    var failure: (any Error)? {
        if let admission, !admission.accepts() { return HostConnectionFailure.notReady }
        return sendFailure
    }

    init(maxPending: Int, send: @escaping Send, onFailure: @escaping FailureHandler,
         admission: AmbientSendAdmission? = nil) {
        self.admission = admission
        self.maxPending = maxPending
        self.send = send
        self.onFailure = onFailure
    }

    var hasFailed: Bool { failure != nil }
    var pendingCount: Int { pending.count }

    private(set) var droppedCaptureBuffers = 0
    /// Counts a capture buffer discarded before conversion (a gap in audio, not in sequence numbers).
    func recordCaptureDrop() { droppedCaptureBuffers += 1 }

    @discardableResult
    func enqueue(_ payload: AudioPayload) -> Bool {
        enqueue([payload])
    }

    /// One conversion can produce several chunks. Admit the batch in order on one actor hop.
    @discardableResult
    func enqueue(_ payloads: [AudioPayload]) -> Bool {
        guard !payloads.isEmpty, failure == nil else { return false }
        let previousDrops = droppedCount
        for payload in payloads {
            pending.append(payload)
            if pending.count > maxPending,
               let index = pending.firstIndex(where: { $0.sequence != 0 && !$0.isFinal }) {
                pending.remove(at: index)
                droppedCount += 1
            }
        }
        if !draining {
            draining = true
            Task { await self.drain() }
        }
        return droppedCount != previousDrops
    }

    func waitUntilIdle() async {
        guard draining else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func drain() async {
        while failure == nil, !pending.isEmpty {
            let next = pending.removeFirst()
            do {
                try await AmbientSendAdmission.$current.withValue(admission) {
                    guard AmbientSendAdmission.isCurrent else { throw HostConnectionFailure.notReady }
                    try await send(next)
                }
            } catch {
                sendFailure = error
                pending.removeAll()
                await onFailure(self, error)
            }
        }
        // Admission retirement drops captured audio without notifying onFailure: the caller already owns
        // that retirement. A thrown send error still notifies through the existing catch path above.
        if let admission, !admission.accepts() { pending.removeAll() }
        draining = false
        idleWaiters.forEach { $0.resume() }
        idleWaiters.removeAll()
    }
}

/// Capture buffers waiting for conversion, bounded by the source audio they hold rather than their count, since
/// tap buffer sizes and route sample rates vary. The newest buffer is always kept.
actor AmbientCaptureBacklog {
    private let limit: Double
    private var buffers: [AudioCaptureBuffer] = []
    private var seconds = 0.0
    private var finished = false
    private var waiter: CheckedContinuation<AudioCaptureBuffer?, Never>?

    init(limit: Double) { self.limit = limit }

    /// Returns how many of the oldest buffers were dropped to stay within the limit.
    func push(_ buffer: AudioCaptureBuffer) -> Int {
        #if os(macOS)
        let needsHold = buffer.echoSelection != nil
        #else
        let needsHold = false
        #endif
        if let waiter, !needsHold {
            self.waiter = nil
            waiter.resume(returning: buffer)
            return 0
        }
        buffers.append(buffer)
        seconds += Self.duration(buffer)
        var dropped = 0
        while seconds > limit, buffers.count > 1 {
            let oldest = buffers.removeFirst()
            seconds -= Self.duration(oldest)
            #if os(macOS)
            oldest.echoSelection?.invalidate()
            buffer.echoSelection?.invalidate()
            #endif
            dropped += 1
        }
        #if os(macOS)
        if dropped > 0 { retireSelections() }
        #endif
        waiter?.resume(returning: nil)
        waiter = nil
        return dropped
    }

    #if os(macOS)
    func retireSelections() {
        buffers.forEach { $0.echoSelection?.invalidate() }
    }
    #endif

    func finish() {
        finished = true
        waiter?.resume(returning: nil)
        waiter = nil
    }

    func next() async -> AudioCaptureBuffer? {
        while true {
            if let first = buffers.first {
                #if os(macOS)
                if !finished, let selection = first.echoSelection, selection.holds,
                   ContinuousClock.now < selection.deadline {
                    try? await Task.sleep(until: min(selection.deadline, .now.advanced(by: .milliseconds(5))))
                    continue
                }
                #endif
                let buffer = buffers.removeFirst()
                seconds -= Self.duration(buffer)
                return buffer
            }
            guard !finished else { return nil }
            if let direct = await withCheckedContinuation({ waiter = $0 }) { return direct }
        }
    }

    private static func duration(_ buffer: AudioCaptureBuffer) -> Double {
        Double(buffer.pcmBuffer.frameLength) / max(buffer.pcmBuffer.format.sampleRate, 1)
    }
}

/// Streams the microphone to a host as ambient audio (#203). It reuses the injected capture seam instead of
/// owning an audio session: `ManagedAudioSession` still activates and configures the session, and the caller
/// decides when streaming may run (PR 5 limits it to the foreground). One stream identity per `start()`;
/// sequence numbers start at zero and `stop()` always ends the stream with a `final: true` segment unless the
/// sender has already failed. A send failure (for example a host without `stream_audio`) stops capture.
@MainActor
@Observable
public final class AmbientAudioStreamer {
    public typealias Send = @Sendable (AudioPayload) async throws -> Void
    public typealias StreamIdentity = @Sendable () -> UUID
    /// Asked after a send failure whether to continue on a fresh stream (#287); may wait out a backoff first.
    public typealias Recovery = @MainActor (any Error) async -> Bool

    @ObservationIgnored private let capture: any AudioCapturing
    @ObservationIgnored private let send: Send
    @ObservationIgnored private let makeStreamID: StreamIdentity
    @ObservationIgnored private let maxBacklogChunks: Int
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private let admission = AudioCaptureAdmission()
    var routeAdmissionID: ObjectIdentifier { ObjectIdentifier(admission) }
    @ObservationIgnored private var transportResumeAllowed = false
    @ObservationIgnored private var queue: AmbientAudioSendQueue?
    /// One per `start()`, so a recovered stream's new identity does not orphan the capture run.
    @ObservationIgnored private var run: UUID?
    /// Nil stops capture on the first send failure. Otherwise capture keeps running (the app stays alive in the
    /// background) and, if this returns true, the next audio opens a new stream identity at sequence 0 (#287).
    @ObservationIgnored public var recovery: Recovery?
    /// True for a stream reopened automatically after an interruption (#445): like a recovered stream (#373), its
    /// first segment says `resume`, so it never takes listening back from a device someone moved to meanwhile.
    @ObservationIgnored public var opensAsResume = false
    /// The recovery decision for the current queue's failure, begun by whichever of the failed send or the pump
    /// sees it first, and asked once.
    @ObservationIgnored private var decision: (queue: AmbientAudioSendQueue, task: Task<Bool, Never>)?

    /// True from `start()` until the stream has sent its final segment or its sender failed.
    public private(set) var isStreaming = false
    public private(set) var streamID: UUID?

    @ObservationIgnored let beforeEncode: (@Sendable () async -> Void)?
    @ObservationIgnored let afterEncode: (@Sendable () async -> Void)?

    public convenience init(
        capture: any AudioCapturing,
        maxBacklogChunks: Int = AmbientAudioFormat.maxBacklogChunks,
        makeStreamID: @escaping StreamIdentity = { UUID() },
        send: @escaping Send
    ) {
        self.init(
            capture: capture, maxBacklogChunks: maxBacklogChunks, makeStreamID: makeStreamID,
            beforeEncode: nil, send: send
        )
    }

    /// `beforeEncode` lets tests model a converter slower than real time.
    init(
        capture: any AudioCapturing, maxBacklogChunks: Int, makeStreamID: @escaping StreamIdentity,
        beforeEncode: (@Sendable () async -> Void)?, afterEncode: (@Sendable () async -> Void)? = nil,
        send: @escaping Send
    ) {
        self.capture = capture
        self.maxBacklogChunks = maxBacklogChunks
        self.makeStreamID = makeStreamID
        self.beforeEncode = beforeEncode
        self.afterEncode = afterEncode
        self.send = send
    }

    /// Dropping the owner must not leave the microphone streaming: capture stops, which lets the pump flush and
    /// send the final segment on its own.
    deinit {
        guard pump != nil else { return }
        let capture = capture
        Task { @MainActor in capture.stop() }
    }

    /// Engine capture with voice processing so reply playback is echo-cancelled rather than re-streamed.
    /// Call after `ManagedAudioSession` has activated a play-and-record session.
    public static func voiceProcessingCapture(engine: AVAudioEngine = AVAudioEngine()) throws -> AVAudioEngineCapture {
        try engine.inputNode.setVoiceProcessingEnabled(true)
        return AVAudioEngineCapture(engine: engine)
    }

    /// Segments dropped because the send backlog exceeded one second.
    public var droppedChunkCount: Int { get async { await queue?.droppedCount ?? 0 } }
    /// Capture buffers dropped because more than about one second waited for conversion.
    public var droppedCaptureBufferCount: Int { get async { await queue?.droppedCaptureBuffers ?? 0 } }

    public func start() throws {
        guard pump == nil else { throw AudioCaptureError.alreadyRunning }
        let identity = makeStreamID()
        let encoder = try AmbientAudioEncoder(streamID: identity, isResume: opensAsResume)
        let buffers = try AudioCaptureAdmission.$current.withValue(admission) { try capture.start() }
        let current = UUID()
        let queue = makeQueue(run: current)
        self.queue = queue
        run = current
        streamID = identity
        isStreaming = true
        let bounded = Self.bound(buffers, queue: queue)
        let preparation = AmbientCapturePreparation(beforeEncode: beforeEncode, afterEncode: afterEncode,
                                                    admission: admission)
        pump = Task.detached { [weak self] in
            await Self.pump(bounded, encoder: encoder, queue: queue, preparation: preparation) { [weak self] in
                await self?.renew($0, failure: $1, epoch: $2, run: current)
            }
            await self?.stopCapture(ifRun: current, finished: true)
        }
    }

    /// Without a recovery, ending capture on a send failure finishes the buffer stream, so the pump exits
    /// without new audio. With one, the pump asks it on the next buffer.
    private func makeQueue(run current: UUID) -> AmbientAudioSendQueue {
        let epoch = admission.epoch
        let sendAdmission = AmbientSendAdmission { [admission] in admission.accepts(epoch) }
        return AmbientAudioSendQueue(maxPending: maxBacklogChunks, send: send, onFailure: { [weak self] failed, error in
            await self?.sendFailed(failed, failure: error, run: current)
        }, admission: sendAdmission)
    }

    /// A fresh encoder and queue under a new stream identity, or nil (capture stopped) when recovery declines.
    private func renew(
        _ failed: AmbientAudioSendQueue, failure: any Error, epoch: UInt64, run current: UUID
    ) async -> sending (AmbientAudioEncoder, AmbientAudioSendQueue)? {
        guard run == current, admission.accepts(epoch) else { return nil }
        let retry = await decide(failed, failure: failure)?.value
        // The transport can retire this buffer during the decision. Only a new, admitted buffer can
        // consume the next resume, and an obsolete failure must not stop the retained microphone.
        guard admission.accepts(epoch) else { return nil }
        guard retry == true, run == current, pump != nil, failed === queue else {
            stopCapture(ifRun: current)
            return nil
        }
        transportResumeAllowed = false // This decision consumed or superseded the transport's one-shot permission.
        decision = nil
        let identity = makeStreamID()
        guard let encoder = try? AmbientAudioEncoder(streamID: identity, isResume: true) else {
            stopCapture(ifRun: current)
            return nil
        }
        let queue = makeQueue(run: current)
        self.queue = queue
        streamID = identity
        return (encoder, queue)
    }

    /// Stops capture, flushes the converter, sends the final segment, and waits for the backlog to drain.
    public func stop() async {
        guard let pump else { return }
        capture.stop()
        await pump.value
    }

    private func stopCapture(ifRun current: UUID, finished: Bool = false) {
        guard run == current, pump != nil else { return }
        transportResumeAllowed = false
        capture.stop()
        if finished { pump = nil; run = nil; isStreaming = false }
    }
}

extension AmbientAudioStreamer {
    /// The capture seam's stream is unbounded and fed from the audio tap without blocking. A forwarder drains it
    /// promptly into a backlog bounded by audio duration, so a slow converter cannot accumulate stale audio.
    private nonisolated static func bound(
        _ buffers: AsyncStream<AudioCaptureBuffer>, queue: AmbientAudioSendQueue
    ) -> AmbientCaptureBacklog {
        let backlog = AmbientCaptureBacklog(limit: AmbientAudioFormat.maxPendingCaptureSeconds)
        Task.detached {
            for await buffer in buffers {
                for _ in 0..<(await backlog.push(buffer)) { await queue.recordCaptureDrop() }
            }
            await backlog.finish()
        }
        return backlog
    }

    private nonisolated static func pump(
        _ buffers: AmbientCaptureBacklog, encoder initial: AmbientAudioEncoder,
        queue initialQueue: AmbientAudioSendQueue, preparation: AmbientCapturePreparation,
        renew: @Sendable (AmbientAudioSendQueue, any Error, UInt64) async -> sending
            (AmbientAudioEncoder, AmbientAudioSendQueue)?
    ) async {
        var encoder = initial
        var queue = initialQueue
        var converted = true
        #if os(macOS)
        let lookup = AmbientEncoderLookup()
        #endif
        while let buffer = await buffers.next() {
            guard await preparation.accepts(buffer) else { continue }
            if let failure = await queue.failure {
                #if os(macOS)
                buffer.echoSelection?.invalidate()
                await buffers.retireSelections()
                #endif
                guard let renewed = await renew(queue, failure, buffer.admissionEpoch) else {
                    if !preparation.admission.accepts(buffer.admissionEpoch) { continue }
                    converted = false
                    break
                }
                (encoder, queue) = renewed
                #if os(macOS)
                await buffers.retireSelections()
                #endif
                // Taken before the backoff, so it may be seconds old: the new stream starts with fresh audio.
                continue
            }
            #if os(macOS)
            if let selection = buffer.echoSelection,
               !(await preparation.substitute(selection, in: buffer, using: lookup)) { continue }
            #endif
            guard let segments = try? encoder.encode(buffer.pcmBuffer) else {
                converted = false
                break
            }
            await enqueue(segments, from: buffer, on: queue, backlog: buffers)
            await preparation.afterEncode?()
        }
        let tail = converted ? ((try? encoder.finish()) ?? encoder.abandon()) : encoder.abandon()
        await queue.enqueue(tail)
        await queue.waitUntilIdle()
    }

    private nonisolated static func enqueue(
        _ segments: [AudioPayload], from buffer: AudioCaptureBuffer, on queue: AmbientAudioSendQueue,
        backlog: AmbientCaptureBacklog
    ) async {
        #if os(macOS)
        if await queue.enqueue(segments) {
            buffer.echoSelection?.invalidate()
            await backlog.retireSelections()
        }
        #else
        await queue.enqueue(segments)
        #endif
    }
}

/// Recovering from a send failure on a fresh stream (#287).
extension AmbientAudioStreamer {
    /// The send error that ended the current or last stream, if any.
    public var failure: (any Error)? { get async { await queue?.failure } }

    /// Decides at once, so a final refusal stops capture without waiting for more audio.
    private func sendFailed(_ failed: AmbientAudioSendQueue, failure: any Error, run current: UUID) {
        guard run == current, failed === queue, !admission.isPaused else { return }
        guard let task = decide(failed, failure: failure) else { return stopCapture(ifRun: current) }
        let epoch = admission.epoch
        Task { @MainActor [weak self] in
            guard !(await task.value), let self, self.admission.accepts(epoch), self.queue === failed else { return }
            self.stopCapture(ifRun: current)
        }
    }

    /// The one recovery decision for `failed`, nil without a recovery or once a newer queue has replaced it.
    private func decide(_ failed: AmbientAudioSendQueue, failure: any Error) -> Task<Bool, Never>? {
        guard failed === queue else { return nil }
        if let decision, decision.queue === failed { return decision.task }
        let allowed = transportResumeAllowed
        transportResumeAllowed = false
        guard allowed || recovery != nil else { return nil }
        let task = Task { @MainActor in
            if allowed { return true }
            return await self.recovery?(failure) ?? false
        }
        decision = (failed, task)
        return task
    }
}

// #904: the audio session stays active in the background. No suspended PCM enters a stream or a backlog.
extension AmbientAudioStreamer {
    func suspendTransport() {
        transportResumeAllowed = false
        admission.setPaused(true)
    }
    func resumeTransport() {
        transportResumeAllowed = true
        decision = nil
        admission.setPaused(false)
    }
    func discardCapture() { admission.setPaused(true); capture.stop() }
}

#if os(macOS)
/// Keeps the encoder's ready-result lookup and interpolation apart from both AEC work and socket sends.
private actor AmbientEncoderLookup {
    private let queue = DispatchSerialQueue(label: "HailCore.AmbientEncoderLookup", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func take(_ selection: AmbientLiveEchoCapture.Selection) -> (samples: [Int16], accepts: @Sendable () -> Bool)? {
        selection.take()
    }
}
#endif

/// The converter hook may suspend; check the capture epoch after it, before touching PCM.
private struct AmbientCapturePreparation: Sendable {
    let beforeEncode: (@Sendable () async -> Void)?
    let afterEncode: (@Sendable () async -> Void)?
    let admission: AudioCaptureAdmission
    func accepts(_ buffer: AudioCaptureBuffer) async -> Bool {
        await beforeEncode?()
        let accepted = admission.accepts(buffer.admissionEpoch)
        #if os(macOS)
        if !accepted { buffer.echoSelection?.invalidate() }
        #endif
        return accepted
    }

    #if os(macOS)
    func substitute(_ selection: AmbientLiveEchoCapture.Selection, in buffer: AudioCaptureBuffer,
                    using lookup: AmbientEncoderLookup) async -> Bool {
        let replacement = await lookup.take(selection)
        guard admission.accepts(buffer.admissionEpoch) else { selection.invalidate(); return false }
        if let replacement, selection.holds, replacement.accepts() {
            AmbientFrameEchoCapture.LiveSpan.apply(replacement.samples, to: buffer.pcmBuffer)
        }
        return true
    }
    #endif
}

/// An immutable capture-epoch predicate accompanies queued and in-flight sends through executor hops.
/// Nil preserves existing send behavior; the restore slice supplies the capture gate and its sampled epoch.
struct AmbientSendAdmission: Sendable {
    @TaskLocal static var current: AmbientSendAdmission?
    let accepts: @Sendable () -> Bool
    static var isCurrent: Bool { current?.accepts() ?? true }
}
