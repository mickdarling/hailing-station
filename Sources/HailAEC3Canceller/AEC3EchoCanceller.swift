public import HailCore

/// Owns one capture run. Serialize all calls, including diagnostics access and reset, on its owner.
/// Native processing runs inline once a 10 ms block is full. Call from a lane that permits allocation.
public final class AEC3EchoCanceller: FrameEchoCanceller {
    private static let warmUpBlocks = 20
    private let calls: AEC3NativeCalls
    private var native: AEC3Native?
    private var format: EchoPCMFormat?
    private var nextCaptureSample: Int64?
    private var discontinuityEnd = Int64.min
    private var captureTail: [Int16] = []
    private var reference = AEC3PCMBuffer()
    private var cleaned = AEC3PCMBuffer()
    private var warmUpRemaining = AEC3EchoCanceller.warmUpBlocks
    private var erle = AEC3ERLE()

    public private(set) var diagnostics = EchoDiagnostics(state: .unconfigured)
    public var outputLatencySamples: Int64 { Int64((format?.sampleRate ?? 0) / 100) }

    public convenience init() { self.init(calls: AEC3NativeCalls()) }

    init(calls: AEC3NativeCalls) { self.calls = calls }

    public static func register(in registry: inout EchoCancellerRegistry) {
        registry.register("aec3") { .frames(AEC3EchoCanceller()) }
    }

    /// Accepts 16, 32 or 48 kHz with one or two channels. The caller owns any resampling.
    public func configure(format: EchoPCMFormat) throws(EchoCancellerError) {
        try checkFailed()
        guard [16_000, 32_000, 48_000].contains(format.sampleRate), [1, 2].contains(format.channels) else {
            throw fail(.unsupportedFormat)
        }
        self.format = format
        try restart(format: format)
    }

    public func render(reference: EchoPCMFrame) throws(EchoCancellerError) {
        let end = try validatedEnd(of: reference)
        self.reference.append(reference.samples, in: reference.startSample..<end)
    }

    public func process(capture: EchoPCMFrame) throws(EchoCancellerError)
        -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) {
        let end = try validatedEnd(of: capture)
        let latency = outputLatencySamples
        let (dueStart, overflow) = capture.startSample.subtractingReportingOverflow(latency)
        guard !overflow else { throw fail(.invalidFrame) }
        if let nextCaptureSample, nextCaptureSample != capture.startSample {
            try restart(format: capture.format)
            discontinuityEnd = end
        }
        nextCaptureSample = end
        try processFullBlocks(from: capture)

        let output = cleaned.take(dueStart..<(end - latency), channels: capture.format.channels)
        if dueStart >= discontinuityEnd, let health = output.diagnostics {
            return (EchoPCMFrame(format: capture.format, startSample: dueStart, samples: output.samples), health)
        }
        let state: EchoDiagnostics.State = diagnostics.requiresMasking ? .adapting : .outputUnavailable
        let health = EchoDiagnostics(state: state, estimatedDelayMilliseconds: diagnostics.estimatedDelayMilliseconds)
        let silence = [Int16](repeating: 0, count: capture.samples.count)
        return (EchoPCMFrame(format: capture.format, startSample: dueStart, samples: silence), health)
    }

    public func reset() {
        clearRun()
        format = nil
        diagnostics = EchoDiagnostics(state: .unconfigured)
    }

    private func processFullBlocks(from capture: EchoPCMFrame) throws(EchoCancellerError) {
        let channels = capture.format.channels
        let blockLength = Int(outputLatencySamples) * channels
        var blockStart = capture.startSample - Int64(captureTail.count / channels)
        var offset = 0
        while offset < capture.samples.count {
            let count = min(blockLength - captureTail.count, capture.samples.count - offset)
            captureTail.append(contentsOf: capture.samples[offset..<(offset + count)])
            offset += count
            if captureTail.count == blockLength {
                let blockEnd = blockStart + outputLatencySamples
                try processBlock(blockStart..<blockEnd, channels: channels)
                blockStart = blockEnd
            }
        }
    }

    private func processBlock(_ interval: Range<Int64>, channels: Int) throws(EchoCancellerError) {
        guard let native else { throw fail(.unconfigured) }
        let render = reference.take(interval, channels: channels).samples
        var output = captureTail
        captureTail = []
        let inputPower = AEC3ERLE.power(output)
        let delay: UInt32?
        do {
            delay = try native.process(reference: render, capture: &output)
        } catch {
            throw fail(error)
        }
        let ready = warmUpRemaining == 0 && delay != nil
        if warmUpRemaining > 0 { warmUpRemaining -= 1 }
        let estimate = erle.update(reference: render, capturePower: inputPower, output: output)
        diagnostics = EchoDiagnostics(state: ready ? .ready : .adapting, estimatedDelayMilliseconds: delay,
                                      coarseERLEDecibels: ready ? estimate : nil)
        if ready, interval.upperBound > discontinuityEnd {
            cleaned.append(output, in: interval, diagnostics: diagnostics)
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

    private func restart(format: EchoPCMFormat) throws(EchoCancellerError) {
        clearRun()
        do {
            native = try AEC3Native(format: format, calls: calls)
            diagnostics = EchoDiagnostics(state: .adapting)
        } catch {
            throw fail(error)
        }
    }

    private func clearRun() {
        native = nil
        nextCaptureSample = nil
        discontinuityEnd = .min
        captureTail = []
        reference = AEC3PCMBuffer()
        cleaned = AEC3PCMBuffer()
        warmUpRemaining = Self.warmUpBlocks
        erle = AEC3ERLE()
    }

    private func fail(_ error: EchoCancellerError) -> EchoCancellerError {
        clearRun()
        diagnostics = EchoDiagnostics(state: .failed(error))
        return error
    }
}
