public import HailCore

/// Owns one capture run. Serialize all calls, including diagnostics access and reset, on its owner.
/// The owner can allocate when assembling blocks but never waits for native processing on submission.
public final class AEC3EchoCanceller: LiveFrameEchoCanceller {
    private static let warmUpBlocks = 20
    private static let maximumReferenceSpans = 512
    private let worker: AEC3Worker
    private let lagOverride: Int64?
    private var format: EchoPCMFormat?
    private var blockSamples: Int64 = 0
    private var nativeLag: Int64 = 0
    private var nextCaptureSample: Int64?
    private var readyFrom: Int64 = .max
    private var captureTail: [Int16] = []
    private var reference = AEC3PCMBuffer()

    public var diagnostics: EchoDiagnostics { worker.diagnostics }
    public var outputLatencySamples: Int64 { blockSamples + nativeLag }
    public private(set) var outputSpreadSamples: Int64 = 0
    // Native reads the whole current block before returning any position in that block.
    public var outputLookbehindSamples: Int64 { max(0, outputLatencySamples - 1) }

    public convenience init() { self.init(calls: AEC3NativeCalls()) }

    init(calls: AEC3NativeCalls, executor: AEC3Worker.Executor? = nil, nativeLag: Int64? = nil) {
        worker = AEC3Worker(calls: calls, executor: executor)
        lagOverride = nativeLag
    }

    public static func register(in registry: inout EchoCancellerRegistry) {
        registry.register("aec3") { .frames(AEC3EchoCanceller()) }
    }

    /// Accepts 16, 32 or 48 kHz with one or two channels. The caller owns any resampling.
    public func configure(format: EchoPCMFormat) throws(EchoCancellerError) {
        try configureTimeline(format)
        do {
            try worker.prepare(format: format)
        } catch {
            throw fail(error)
        }
    }

    public func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError) {
        try configureTimeline(format)
        worker.invalidate(with: EchoDiagnostics(state: .adapting), delivery: .separateLookup)
    }

    private func configureTimeline(_ format: EchoPCMFormat) throws(EchoCancellerError) {
        try checkFailed()
        guard let lag = AEC3Native.pcmLagSamples[format.sampleRate],
              let spread = AEC3Native.pcmSpreadSamples[format.sampleRate], [1, 2].contains(format.channels) else {
            throw fail(.unsupportedFormat)
        }
        self.format = format
        blockSamples = Int64(format.sampleRate / 100)
        nativeLag = lagOverride ?? lag
        outputSpreadSamples = spread
        clearTimeline()
    }

    public func render(reference: EchoPCMFrame) throws(EchoCancellerError) {
        let end = try validatedEnd(of: reference)
        let channels = reference.format.channels
        let limits = (samples: Int(blockSamples) * channels * AEC3Worker.maximumQueuedBlocks,
                      spans: Self.maximumReferenceSpans)
        guard self.reference.append(reference.samples, in: reference.startSample..<end, channels: channels,
                                    limits: limits) else { throw fail(.processingFailed) }
    }

    public func process(capture: EchoPCMFrame) throws(EchoCancellerError)
        -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) {
        let end = try validatedEnd(of: capture)
        let latency = outputLatencySamples
        let (dueStart, overflow) = capture.startSample.subtractingReportingOverflow(latency)
        guard !overflow else { throw fail(.invalidFrame) }

        try submit(capture: capture)

        let output = worker.take(dueStart..<(end - latency), channels: capture.format.channels)
        if case .failed(let error) = output.diagnostics.state { throw fail(error) }
        let samples = output.samples ?? [Int16](repeating: 0, count: capture.samples.count)
        return (EchoPCMFrame(format: capture.format, startSample: dueStart, samples: samples), output.diagnostics)
    }

    public func submit(capture: EchoPCMFrame) throws(EchoCancellerError) {
        let end = try validatedEnd(of: capture)
        guard capture.startSample >= Int64.min + outputLatencySamples else { throw fail(.invalidFrame) }
        startTimelineIfNeeded(at: capture.startSample, end: end)
        nextCaptureSample = end
        try submitFullBlocks(from: capture)
    }

    public func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame] { worker.readReady }

    public func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
        try worker.retireReady(in: interval)
    }

    public func reset() {
        clearTimeline()
        format = nil
        blockSamples = 0
        nativeLag = 0
        outputSpreadSamples = 0
        worker.invalidate(with: EchoDiagnostics(state: .unconfigured))
    }

    private func startTimelineIfNeeded(at start: Int64, end: Int64) {
        guard nextCaptureSample != start else { return }
        let discontinuous = nextCaptureSample != nil
        if discontinuous {
            clearTimeline()
            worker.invalidate(with: EchoDiagnostics(state: .adapting))
        }
        let warmUpEnd = Self.advanced(start, by: Int64(Self.warmUpBlocks) * blockSamples)
        let maskEnd = discontinuous ? max(warmUpEnd, end) : warmUpEnd
        // Extend the warm-up and discontinuity mask through the native tail.
        readyFrom = Self.advanced(maskEnd, by: nativeLag == 0 ? 0 : outputSpreadSamples)
    }

    private static func advanced(_ start: Int64, by distance: Int64) -> Int64 {
        let (end, overflow) = start.addingReportingOverflow(distance)
        return overflow ? .max : end
    }

    private func submitFullBlocks(from capture: EchoPCMFrame) throws(EchoCancellerError) {
        let channels = capture.format.channels
        let blockLength = Int(blockSamples) * channels
        guard capture.samples.count <= blockLength * AEC3Worker.maximumQueuedBlocks else {
            throw fail(.processingFailed)
        }
        var blockStart = capture.startSample - Int64(captureTail.count / channels)
        reference.discard(before: blockStart)
        var offset = 0
        while offset < capture.samples.count {
            let count = min(blockLength - captureTail.count, capture.samples.count - offset)
            captureTail.append(contentsOf: capture.samples[offset..<(offset + count)])
            offset += count
            if captureTail.count == blockLength {
                let blockEnd = blockStart + blockSamples
                let render = reference.take(blockStart..<blockEnd, channels: channels).samples
                let source = (blockStart - nativeLag)..<(blockEnd - nativeLag)
                let block = AEC3Worker.Block(format: capture.format, source: source, readyFrom: readyFrom,
                                             reference: render, capture: captureTail)
                captureTail = []
                guard worker.submit(block) else { throw fail(.processingFailed) }
                blockStart = blockEnd
            }
        }
    }

    private func validatedEnd(of frame: EchoPCMFrame) throws(EchoCancellerError) -> Int64 {
        try checkFailed()
        guard let format else { throw fail(.unconfigured) }
        guard frame.format == format, let end = frame.endSample else { throw fail(.invalidFrame) }
        return end
    }

    private func checkFailed() throws(EchoCancellerError) {
        if case .failed(let error) = diagnostics.state { throw error }
    }

    private func clearTimeline() {
        nextCaptureSample = nil
        readyFrom = .max
        captureTail = []
        reference = AEC3PCMBuffer()
    }

    private func fail(_ error: EchoCancellerError) -> EchoCancellerError {
        clearTimeline()
        let health = worker.invalidate(with: EchoDiagnostics(state: .failed(error)))
        if case .failed(let latched) = health.state { return latched }
        return error
    }
}
