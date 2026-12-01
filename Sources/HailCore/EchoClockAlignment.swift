/// Relates both PCM timelines to the same monotonic timebase. Observe the time of the
/// first sample, rather than the time a callback happens to be delivered.
struct EchoClockAlignment {
    enum Stream {
        case render, capture
    }

    enum Failure: Error, Equatable {
        case invalidTimestamp, discontinuity, clockStep
    }

    fileprivate struct Anchor {
        let sample: Int64
        let time: UInt64
        let priorPeriod: ClosedRange<Double>?
    }

    struct Mapping {
        fileprivate let render: ArraySlice<Anchor>
        fileprivate let capture: Anchor
        fileprivate let nominalPeriod: Double
        fileprivate let nominalPeriods: ClosedRange<Double>

        /// Use measured rates to choose a group and nominal drift bounds to verify its timing.
        func renderSample(atCaptureOffset offset: Int) -> Int64? {
            guard offset >= 0 else { return nil }
            let capturePeriod = estimatePeriod(from: capture.priorPeriod)
            let captureElapsed = Double(offset) * capturePeriod
            let captureError = Double(offset) * maximumDeviation(from: capturePeriod, in: nominalPeriods)

            let next = firstAnchor(after: captureElapsed)
            let anchor = render[max(render.startIndex, next - 1)]
            let elapsed = captureElapsed - elapsedFromCapture(to: anchor)
            let renderRate = 1 / estimatePeriod(from: measuredRenderPeriod(next: next, anchor: anchor))
            let rates = (1 / nominalPeriods.upperBound)...(1 / nominalPeriods.lowerBound)
            let rateError = maximumDeviation(from: renderRate, in: rates)
            let timeErrorInSamples = (captureError + EchoClockAlignment.elapsedTolerance) * rates.upperBound
            // Reserve half a sample for rounding. Use the slowest rate to cap the true time error.
            let tolerance = EchoClockAlignment.alignmentTolerance * rates.lowerBound
            let horizon = (tolerance - timeErrorInSamples - 0.5) / rateError
            guard abs(elapsed) <= horizon else { return nil }

            let fractional = elapsed * renderRate
            let rounded = fractional.rounded()
            if render.count == 1, anchor.priorPeriod == nil {
                // During warm-up, require a unique sample until a render rate has been measured.
                let uncertainty = abs(elapsed) * rateError + timeErrorInSamples
                guard abs(fractional - rounded) + uncertainty < 0.5 else { return nil }
            }
            guard let delta = Int64(exactly: rounded) else { return nil }
            let (sample, overflow) = anchor.sample.addingReportingOverflow(delta)
            return overflow ? nil : sample
        }

        private func measuredRenderPeriod(next: Int, anchor: Anchor) -> ClosedRange<Double>? {
            if next == render.startIndex { return nil }
            return next == render.endIndex ? anchor.priorPeriod : render[next].priorPeriod
        }

        private func estimatePeriod(from measured: ClosedRange<Double>?) -> Double {
            guard let measured else { return nominalPeriod }
            return (measured.lowerBound + measured.upperBound) / 2
        }

        private func maximumDeviation(from estimate: Double, in bounds: ClosedRange<Double>) -> Double {
            max(abs(estimate - bounds.lowerBound), abs(estimate - bounds.upperBound))
        }

        private func firstAnchor(after captureElapsed: Double) -> Int {
            var lower = render.startIndex
            var upper = render.endIndex
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if elapsedFromCapture(to: render[middle]) <= captureElapsed {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            return lower
        }

        private func elapsedFromCapture(to anchor: Anchor) -> Double {
            if anchor.time >= capture.time { return Double(anchor.time - capture.time) }
            return -Double(capture.time - anchor.time)
        }
    }

    private static let nanosecondsPerSecond = 1_000_000_000.0
    private static let maximumDrift = 0.001
    private static let alignmentTolerance = nanosecondsPerSecond / 1_000
    // Integer nanosecond timestamps can differ by one tick from the exact elapsed time.
    private static let elapsedTolerance = 1.0

    private let nominalPeriod: Double
    private let nominalPeriods: ClosedRange<Double>?
    private let maximumPeriodChange: Double
    private var render: [Anchor] = []
    private var firstRenderIndex = 0
    private var capture: Anchor?

    init(sampleRate: Int) {
        let drift = Self.maximumDrift
        let period = sampleRate > 0 ? Self.nanosecondsPerSecond / Double(sampleRate) : 0
        nominalPeriod = period
        nominalPeriods = sampleRate > 0 ? (period / (1 + drift))...(period / (1 - drift)) : nil
        maximumPeriodChange = period / (1 - drift) - period
    }

    mutating func observe(_ stream: Stream, sample: Int64, time: UInt64?) throws(Failure) {
        guard let time, let nominalPeriods else {
            reset()
            throw .invalidTimestamp
        }
        do {
            switch stream {
            case .render:
                let next = try anchor(sample: sample, time: time, after: render.last, in: nominalPeriods)
                render.append(next)
            case .capture: capture = try anchor(sample: sample, time: time, after: capture, in: nominalPeriods)
            }
        } catch {
            reset()
            throw error
        }
    }

    /// Keep the anchor at or immediately before the oldest retained group and every later anchor.
    mutating func discardRenderAnchors(before sample: Int64) {
        while firstRenderIndex + 1 < render.count, render[firstRenderIndex + 1].sample <= sample {
            firstRenderIndex += 1
        }
        if firstRenderIndex > 0, firstRenderIndex >= render.count - firstRenderIndex {
            render.removeFirst(firstRenderIndex)
            firstRenderIndex = 0
        }
    }

    /// The mapping starts at the latest capture observation. The owner masks the span if any group is uncertain.
    func mapping() -> Mapping? {
        guard let capture, let nominalPeriods, !render.isEmpty else { return nil }
        return Mapping(render: render[firstRenderIndex...], capture: capture,
                       nominalPeriod: nominalPeriod, nominalPeriods: nominalPeriods)
    }

    mutating func reset() {
        render.removeAll()
        firstRenderIndex = 0
        capture = nil
    }

    private func anchor(
        sample: Int64, time: UInt64, after previous: Anchor?, in nominal: ClosedRange<Double>
    ) throws(Failure) -> Anchor {
        guard let previous else { return Anchor(sample: sample, time: time, priorPeriod: nil) }
        guard time > previous.time else { throw .clockStep }
        let (delta, overflow) = sample.subtractingReportingOverflow(previous.sample)
        guard !overflow, delta > 0 else { throw .discontinuity }
        let elapsed = Double(time - previous.time)
        var lower = max(nominal.lowerBound, (elapsed - Self.elapsedTolerance) / Double(delta))
        var upper = min(nominal.upperBound, (elapsed + Self.elapsedTolerance) / Double(delta))
        if let established = previous.priorPeriod {
            lower = max(lower, established.lowerBound - maximumPeriodChange)
            upper = min(upper, established.upperBound + maximumPeriodChange)
        }
        // Reject intervals outside the permitted rate range instead of keeping a shifted anchor.
        guard lower <= upper else { throw .clockStep }
        return Anchor(sample: sample, time: time, priorPeriod: lower...upper)
    }
}
