/// A tag-only worker for one capture run. Use a single serial owner, off the audio thread.
public final class SelfEchoClassifier {
    public enum Alignment: Sendable {
        case aligned, masked, uncertain
    }

    public enum Route: Sendable {
        /// Supply cleaned output for the same span only when the frame canceller reports ready.
        case frameCanceller(raw: EchoPCMFrame, readyResidual: EchoPCMFrame?)
        /// Supply cleaned capture from a qualified, running voice processing graph.
        case voiceProcessing(cleaned: EchoPCMFrame)

        fileprivate var isVoiceProcessing: Bool {
            if case .voiceProcessing = self { return true }
            return false
        }
    }

    private let configuration: Configuration
    private let spectrum: SelfEchoSpectrum?
    private var timeline: SelfEchoTimeline?
    private var previous: SelfEchoHop?
    private var pending: SelfEchoTag?
    private var noiseFloorDBFS: Double?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        spectrum = configuration.enabled ? SelfEchoSpectrum(configuration: configuration) : nil
    }

    /// Discards pending tags and restarts warm-up. Call this when the physical route changes, even if
    /// it keeps the same mode and format. A mode change, format change or clock discontinuity also resets.
    public func reset() {
        timeline = nil
        pending = nil
        noiseFloorDBFS = nil
        invalidateAnalysis()
    }

    /// Submit one 100 ms block. Every usable frame must match the reference's format and span.
    /// At rates with fractional hop sizes, use boundaries floor(n × rate / 10) relative to the run start.
    /// The reference supplies the capture clock even for masked blocks, whose sample values are ignored.
    /// Use nil replyID in reference silence so the worker can track the noise floor.
    ///
    /// A returned tag may cover earlier hops when a gap or class change closes their span.
    /// Only the newest half of the analysis window can become a new claim.
    public func classify(
        replyID: String?, reference: EchoPCMFrame, route: Route, alignment: Alignment
    ) -> SelfEchoTag? {
        guard configuration.enabled else { return nil }
        guard reference.startSample >= 0, let end = reference.endSample,
              reference.format.sampleRate >= configuration.hopsPerSecond else {
            reset()
            return nil
        }
        let eligibleStart = accept(reference, end: end, route: route)
        guard timeline != nil else { return nil }
        guard alignment == .aligned,
              let current = SelfEchoHop(reference: reference, route: route, count: configuration.hopSamples) else {
            invalidateAnalysis()
            return append(nil)
        }

        let tag = previous.flatMap {
            let decision = assess(previous: $0, current: current)
            return eligibleStart.flatMap { makeTag(decision, replyID: replyID, from: $0, to: end) }
        }
        previous = current
        return append(tag)
    }

    /// Returns the final pending span and ends the run. Call before a run ends if its last tag is still useful.
    public func finish() -> SelfEchoTag? {
        defer { reset() }
        return pending
    }

    private func accept(_ reference: EchoPCMFrame, end: Int64, route: Route) -> Int64? {
        let start = reference.startSample
        let format = reference.format
        if timeline?.end != start || timeline?.format != format
            || timeline?.isVoiceProcessing != route.isVoiceProcessing {
            reset()
            timeline = SelfEchoTimeline(format: format, isVoiceProcessing: route.isVoiceProcessing, end: start)
        }
        let eligibleStart = timeline?.eligibleStart(configuration: configuration)
        if timeline?.advance(to: end, configuration: configuration) != true {
            reset()
        }
        return eligibleStart
    }

    private func invalidateAnalysis() {
        previous = nil
        spectrum?.reset()
    }

    private func assess(
        previous: SelfEchoHop, current: SelfEchoHop
    ) -> (classification: SelfEchoTag.Classification, confidence: Double?)? {
        let referenceWindowDBFS = SelfEchoHop.decibels((previous.referencePower + current.referencePower) / 2)
        let referenceHopDBFS = SelfEchoHop.decibels(current.referencePower)
        let residual = current.residualDBFS(with: previous)
        let activeFloor = configuration.referenceFloorDBFS
        guard referenceWindowDBFS >= activeFloor, referenceHopDBFS >= activeFloor else {
            if SelfEchoHop.decibels(previous.referencePower) < activeFloor, referenceHopDBFS < activeFloor,
               let residual { trackNoiseFloor(residual) }
            return nil
        }
        guard let spectrum else { return (.mixed, nil) }
        let bands = spectrum.measure(reference: previous.reference + current.reference,
                                     capture: previous.capture + current.capture)
        guard let coherence = spectrum.coherence(bands) else { return (.mixed, nil) }
        let floor = noiseFloorDBFS ?? configuration.minimumNoiseFloorDBFS
        guard let nearEnd = spectrum.nearEndRatioDB(bands) else {
            if !spectrum.hasTransferModel, coherence >= configuration.bootstrapCoherence,
               let residual, residual <= floor {
                spectrum.learn(bands)
            }
            return (.mixed, nil)
        }

        let coherent = coherence >= configuration.coherenceThreshold
        let quiet = nearEnd <= configuration.nearEndThresholdDB
        let residualAtFloor = residual.map { $0 <= floor + configuration.residualHeadroomDB } ?? false
        let confidence = confidence(coherence: coherence, nearEndDB: nearEnd)
        guard coherent, quiet, residualAtFloor else { return (.mixed, confidence) }
        spectrum.learn(bands)
        return (.echoOnly, confidence)
    }

    private func trackNoiseFloor(_ residual: Double) {
        let level = max(configuration.minimumNoiseFloorDBFS, residual)
        let floor = noiseFloorDBFS ?? level
        let distance = level - floor
        let adjustment = distance < 0 ? distance * configuration.noiseFloorFallFraction
            : min(distance, configuration.noiseFloorRiseDBPerHop)
        noiseFloorDBFS = floor + adjustment
    }

    private func confidence(coherence: Double, nearEndDB: Double) -> Double {
        let threshold = configuration.coherenceThreshold
        let coherenceMargin = (coherence - threshold) / (1 - threshold)
        let nearEndMargin = (configuration.nearEndThresholdDB - nearEndDB) / configuration.nearEndConfidenceRangeDB
        return min(1, max(0, min(coherenceMargin, nearEndMargin)))
    }
}

private extension SelfEchoClassifier {
    func makeTag(
        _ decision: (classification: SelfEchoTag.Classification, confidence: Double?)?,
        replyID: String?, from: Int64, to: Int64
    ) -> SelfEchoTag? {
        guard let decision, let replyID else { return nil }
        return SelfEchoTag(replyID: replyID, fromSample: from, toSample: to,
                           classification: decision.classification, confidence: decision.confidence)
    }

    // A hop closes at most one tag, so even alternating classes are capped at ten tags per
    // capture-clock second. The final pending tag stands for a hop already counted on that clock.
    func append(_ tag: SelfEchoTag?) -> SelfEchoTag? {
        let old = pending
        guard let tag, let timeline else {
            pending = nil
            return old
        }
        let limit = timeline.spanLimit(configuration: configuration)
        guard let old else {
            pending = tag
            return nil
        }
        guard old.replyID == tag.replyID, old.classification == tag.classification, old.toSample == tag.fromSample,
              tag.toSample - old.fromSample <= limit else {
            pending = tag
            return old
        }
        let confidence = old.confidence.flatMap { first in tag.confidence.map { min(first, $0) } }
        pending = SelfEchoTag(replyID: tag.replyID, fromSample: old.fromSample, toSample: tag.toSample,
                              classification: tag.classification, confidence: confidence)
        if tag.toSample - old.fromSample == limit {
            defer { pending = nil }
            return pending
        }
        return nil
    }
}
