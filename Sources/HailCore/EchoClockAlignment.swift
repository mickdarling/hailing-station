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
        fileprivate let nominalPeriods: ClosedRange<Double>

        /// Select a group only if the full timing range rounds to that same render position.
        func renderSample(atCaptureOffset offset: Int) -> Int64? {
            guard offset >= 0 else { return nil }
            let capturePeriod = capture.priorPeriod ?? nominalPeriods
            guard let earliest = renderSample(at: Double(offset) * capturePeriod.lowerBound, earliest: true),
                  let latest = renderSample(at: Double(offset) * capturePeriod.upperBound, earliest: false),
                  earliest == latest else { return nil }
            return earliest
        }

        private func renderSample(at captureElapsed: Double, earliest: Bool) -> Int64? {
            let next = firstAnchor(after: captureElapsed)
            let index = max(render.startIndex, next - 1)
            let anchor = render[index]
            let elapsed = captureElapsed - elapsedFromCapture(to: anchor)
            let periods: ClosedRange<Double>
            if next == render.startIndex {
                periods = nominalPeriods
            } else if next == render.endIndex {
                // Extrapolate from the most recent measured interval when playout is still in progress.
                periods = anchor.priorPeriod ?? nominalPeriods
            } else {
                periods = render[next].priorPeriod ?? nominalPeriods
            }

            let usesSlowerPeriod = elapsed >= 0 ? earliest : !earliest
            let period = usesSlowerPeriod ? periods.upperBound : periods.lowerBound
            var fractional = elapsed / period
            if next > render.startIndex, next < render.endIndex {
                // Cap the uncertainty at the next observed position.
                fractional = min(fractional, Double(render[next].sample - anchor.sample))
            }
            guard let delta = Int64(exactly: (fractional + 0.5).rounded(.down)) else { return nil }
            let (sample, overflow) = anchor.sample.addingReportingOverflow(delta)
            return overflow ? nil : sample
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
    // Integer nanosecond timestamps can differ by one tick from the exact elapsed time.
    private static let elapsedTolerance = 1.0

    private let nominalPeriods: ClosedRange<Double>?
    private let maximumPeriodChange: Double
    private var render: [Anchor] = []
    private var firstRenderIndex = 0
    private var capture: Anchor?

    init(sampleRate: Int) {
        let drift = Self.maximumDrift
        let period = sampleRate > 0 ? Self.nanosecondsPerSecond / Double(sampleRate) : 0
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
        return Mapping(render: render[firstRenderIndex...], capture: capture, nominalPeriods: nominalPeriods)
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
