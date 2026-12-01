/// Relates both PCM timelines to the same monotonic timebase. Observe the time of the
/// first sample, rather than the time a callback happens to be delivered.
struct EchoClockAlignment {
    enum Stream {
        case render, capture
    }

    enum Failure: Error, Equatable {
        case invalidTimestamp, discontinuity, clockStep
    }

    struct Mapping {
        fileprivate let renderAnchor: Int64
        fileprivate let renderOffset: Double
        fileprivate let renderPerCaptureSample: Double

        /// Nearest render group. Small clock drift can repeat or skip a group; channels stay together.
        func renderSample(atCaptureOffset offset: Int) -> Int64? {
            let fractionalPosition = renderOffset + Double(offset) * renderPerCaptureSample
            let position = (fractionalPosition + 0.5).rounded(.down)
            guard let delta = Int64(exactly: position) else { return nil }
            let (sample, overflow) = renderAnchor.addingReportingOverflow(delta)
            return overflow ? nil : sample
        }
    }

    private struct Observation {
        let sample: Int64
        let time: UInt64
    }

    private struct Track {
        var baseline: Observation
        var latest: Observation
        var rate: Double
    }

    private static let nanosecondsPerSecond = 1_000_000_000.0
    private static let maximumDrift = 0.001
    // Allow small quantization errors when comparing an integer sample position with elapsed time.
    private static let timestampToleranceSamples = 1.0

    private let nominalRate: Double
    private var render: Track?
    private var capture: Track?

    init(sampleRate: Int) {
        nominalRate = Double(sampleRate) / Self.nanosecondsPerSecond
    }

    mutating func observe(_ stream: Stream, sample: Int64, time: UInt64?) throws(Failure) {
        guard let time, nominalRate > 0 else {
            reset()
            throw .invalidTimestamp
        }
        let observation = Observation(sample: sample, time: time)
        do {
            switch stream {
            case .render: render = try updated(render, with: observation)
            case .capture: capture = try updated(capture, with: observation)
            }
        } catch {
            reset()
            throw error
        }
    }

    /// The mapping starts at the latest capture observation and is valid only for available render history.
    func mapping() -> Mapping? {
        guard let render, let capture else { return nil }
        let renderTime = render.latest.time
        let captureTime = capture.latest.time
        let elapsed = captureTime >= renderTime ? Double(captureTime - renderTime) : -Double(renderTime - captureTime)
        return Mapping(
            renderAnchor: render.latest.sample,
            renderOffset: elapsed * render.rate,
            renderPerCaptureSample: render.rate / capture.rate
        )
    }

    mutating func reset() {
        render = nil
        capture = nil
    }

    private func updated(_ track: Track?, with observation: Observation) throws(Failure) -> Track {
        guard var track else { return Track(baseline: observation, latest: observation, rate: nominalRate) }
        guard observation.time > track.latest.time else { throw .clockStep }
        // Check both the last interval and the calibration window. The latter catches sustained error
        // that could fit inside the per-observation quantization allowance.
        _ = try measuredRate(from: track.latest, to: observation)
        let rate = try measuredRate(from: track.baseline, to: observation)
        let minimum = nominalRate * (1 - Self.maximumDrift)
        let maximum = nominalRate * (1 + Self.maximumDrift)
        track.rate = min(maximum, max(minimum, rate))
        // Rebase periodically so drift estimates can follow a changing rate over a long run.
        if Double(observation.time - track.baseline.time) >= Self.nanosecondsPerSecond {
            track.baseline = observation
        }
        track.latest = observation
        return track
    }

    private func measuredRate(from start: Observation, to end: Observation) throws(Failure) -> Double {
        let (sampleDelta, overflow) = end.sample.subtractingReportingOverflow(start.sample)
        guard !overflow, sampleDelta > 0 else { throw .discontinuity }
        let elapsed = Double(end.time - start.time)
        let expected = elapsed * nominalRate
        let tolerance = expected * Self.maximumDrift + Self.timestampToleranceSamples
        guard abs(Double(sampleDelta) - expected) <= tolerance else { throw .clockStep }
        return Double(sampleDelta) / elapsed
    }
}
