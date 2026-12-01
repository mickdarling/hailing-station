/// Owned and called serially by one capture path. A caller must submit actual playout,
/// including confirmed silence, before asking for the corresponding capture span.
final class EchoCaptureAlignment {
    final class Generation: Sendable {
        fileprivate init() {}
    }

    enum Failure: Error, Equatable {
        case staleGeneration, invalidSpan, discontinuity, clock(EchoClockAlignment.Failure)
        case timingUnavailable, missingRenderHistory, missingCaptureHistory
    }

    enum Output {
        case aligned(reference: EchoPCMFrame, capture: EchoPCMFrame)
        case masked(frame: EchoPCMFrame, diagnostics: EchoDiagnostics, reason: Failure)
    }

    private(set) var generation = Generation()
    private var clock: EchoClockAlignment
    private var render: EchoPCMRing
    private var capture: EchoPCMRing

    init(format: EchoPCMFormat, renderCapacity: Int, captureCapacity: Int) throws(EchoPCMRing.Failure) {
        render = try EchoPCMRing(format: format, capacity: renderCapacity)
        capture = try EchoPCMRing(format: format, capacity: captureCapacity)
        clock = EchoClockAlignment(sampleRate: format.sampleRate)
    }

    @discardableResult
    func reset() -> Generation {
        flush()
        generation = Generation()
        return generation
    }

    @discardableResult
    func reconfigure(
        format: EchoPCMFormat, renderCapacity: Int, captureCapacity: Int
    ) throws(EchoPCMRing.Failure) -> Generation {
        // Retire the old timeline even if the replacement configuration fails.
        reset()
        let newRender = try EchoPCMRing(format: format, capacity: renderCapacity)
        let newCapture = try EchoPCMRing(format: format, capacity: captureCapacity)
        render = newRender
        capture = newCapture
        clock = EchoClockAlignment(sampleRate: format.sampleRate)
        return generation
    }

    /// Returns the number of per-channel render samples evicted.
    @discardableResult
    func recordPlayed(
        _ frame: EchoPCMFrame, at time: UInt64?, generation: Generation
    ) throws(Failure) -> Int {
        try checkGeneration(generation)
        let evicted: Int
        do {
            evicted = try render.append(frame)
        } catch {
            throw invalidate(error == .discontinuity ? .discontinuity : .invalidSpan)
        }
        try observeRender(sample: frame.startSample, time: time)
        return evicted
    }

    /// Cover a gap only when the playout source confirms it was silent for this entire interval.
    @discardableResult
    func recordPlayoutSilence(
        startSample: Int64, sampleCount: Int, at time: UInt64?, generation: Generation
    ) throws(Failure) -> Int {
        try checkGeneration(generation)
        let evicted: Int
        do {
            evicted = try render.appendSilence(startSample: startSample, sampleCount: sampleCount)
        } catch {
            throw invalidate(error == .discontinuity ? .discontinuity : .invalidSpan)
        }
        try observeRender(sample: startSample, time: time)
        return evicted
    }

    /// A malformed interval has no valid output span. If any group lacks a reference within the clock
    /// tolerance, mask the complete capture interval with same-span silence and masking diagnostics.
    func alignCapture(_ frame: EchoPCMFrame, at time: UInt64?, generation: Generation) throws(Failure) -> Output {
        guard generation === self.generation else {
            guard frame.format.sampleRate > 0, frame.endSample != nil else { throw .staleGeneration }
            return masked(frame, reason: .staleGeneration)
        }
        guard frame.format == capture.format, let end = frame.endSample else { throw invalidate(.invalidSpan) }
        do {
            try capture.append(frame)
        } catch {
            return masked(frame, reason: invalidate(.discontinuity))
        }
        do {
            try observe(.capture, sample: frame.startSample, time: time)
        } catch {
            return masked(frame, reason: error)
        }
        guard let mapping = clock.mapping() else { return masked(frame, reason: .timingUnavailable) }
        guard let buffered = try? capture.read(frame.startSample..<end) else {
            return masked(frame, reason: .missingCaptureHistory)
        }
        do {
            let reference = try alignedReference(for: buffered, using: mapping)
            return .aligned(reference: reference, capture: buffered)
        } catch {
            return masked(frame, reason: error)
        }
    }

    private func alignedReference(
        for frame: EchoPCMFrame, using mapping: EchoClockAlignment.Mapping
    ) throws(Failure) -> EchoPCMFrame {
        var samples: [Int16] = []
        samples.reserveCapacity(frame.samples.count)
        for offset in 0..<(frame.samples.count / frame.format.channels) {
            guard let position = mapping.renderSample(atCaptureOffset: offset) else { throw .timingUnavailable }
            guard (try? render.appendGroup(at: position, into: &samples)) != nil else { throw .missingRenderHistory }
        }
        return EchoPCMFrame(format: frame.format, startSample: frame.startSample, samples: samples)
    }

    private func masked(_ frame: EchoPCMFrame, reason: Failure) -> Output {
        let zeros = Array(repeating: Int16(0), count: frame.samples.count)
        let silence = EchoPCMFrame(format: frame.format, startSample: frame.startSample, samples: zeros)
        return .masked(frame: silence, diagnostics: EchoDiagnostics(state: .outputUnavailable), reason: reason)
    }

    private func checkGeneration(_ input: Generation) throws(Failure) {
        guard input === generation else { throw .staleGeneration }
    }

    private func observeRender(sample: Int64, time: UInt64?) throws(Failure) {
        try observe(.render, sample: sample, time: time)
        if let retained = render.retained {
            clock.discardRenderAnchors(before: retained.lowerBound)
        }
    }

    private func observe(
        _ stream: EchoClockAlignment.Stream, sample: Int64, time: UInt64?
    ) throws(Failure) {
        do {
            try clock.observe(stream, sample: sample, time: time)
        } catch {
            throw invalidate(.clock(error))
        }
    }

    private func invalidate(_ reason: Failure) -> Failure {
        flush()
        return reason
    }

    private func flush() {
        render.reset()
        capture.reset()
        clock.reset()
    }
}
