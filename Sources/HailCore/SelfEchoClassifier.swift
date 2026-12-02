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
    private var enabled: Bool
    private var spectrum: SelfEchoSpectrum?
    private var timeline: SelfEchoTimeline?
    /// The previous 100 ms of resampled reference and capture forms a private 200 ms window
    /// with the current hop. It is never exposed and is cleared on reset or disable.
    private var previous: SelfEchoHop?
    private var pending: SelfEchoTag?
    private var noiseFloor = SelfEchoNoiseFloor()
    private var tagRate = SelfEchoTagRate()

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        enabled = configuration.enabled
        spectrum = configuration.enabled ? SelfEchoSpectrum(configuration: configuration) : nil
    }

    /// Disabling discards the analysis window and run state. Enabling starts a fresh capture run.
    public func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        reset()
        spectrum = enabled ? SelfEchoSpectrum(configuration: configuration) : nil
    }

    /// Discards pending tags and restarts warm-up. Call this when the physical route changes, even if
    /// it keeps the same mode and format. A mode change, format change or clock discontinuity also resets.
    public func reset() {
        timeline = nil
        pending = nil
        noiseFloor = SelfEchoNoiseFloor()
        tagRate = SelfEchoTagRate()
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
        guard enabled else { return nil }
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
            noiseFloor.observe(nil, referenceInactive: false, configuration: configuration)
            return emit(append(nil))
        }

        let referenceActive = SelfEchoHop.decibels(current.referencePower) >= configuration.referenceFloorDBFS
        noiseFloor.observe(current.cleanedCaptureDBFS, referenceInactive: !referenceActive,
                           configuration: configuration)
        let tag = previous.flatMap {
            let decision = referenceActive ? assess(previous: $0, current: current) : nil
            return eligibleStart.flatMap { makeTag(decision, replyID: replyID, from: $0, to: end) }
        }
        previous = current
        return emit(append(tag))
    }

    /// Returns the final pending span and ends the run. Call before a run ends if its last tag is still useful.
    public func finish() -> SelfEchoTag? {
        defer { reset() }
        return emit(pending)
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
        guard referenceWindowDBFS >= configuration.referenceFloorDBFS else { return nil }
        let residual = current.residualDBFS(with: previous)
        guard let spectrum, let floor = noiseFloor.establishedDBFS else { return (.mixed, nil) }
        let bands = spectrum.measure(previous: previous, current: current)
        guard let coherence = spectrum.coherence(bands.window) else { return (.mixed, nil) }
        guard let nearEnd = spectrum.nearEndRatioDB(bands.window) else {
            if !spectrum.hasTransferModel, coherence >= configuration.bootstrapCoherence,
               let residual, residual <= floor {
                spectrum.learn(bands.window)
            }
            return (.mixed, nil)
        }

        let coherent = coherence >= configuration.coherenceThreshold
        let quiet = nearEnd <= configuration.nearEndThresholdDB
        let residualLimit = floor + configuration.residualHeadroomDB
        let residualAtFloor = residual.map { $0 <= residualLimit } ?? false
        let confidence = confidence(coherence: coherence, nearEndDB: nearEnd)
        guard coherent, quiet, floor <= configuration.echoOnlyFloorCeilingDBFS, residualAtFloor else {
            return (.mixed, confidence)
        }
        // The tag covers only current. A louder preceding hop can dilute its near-end energy.
        guard let hopNearEnd = spectrum.nearEndRatioDB(bands.hop), let hopResidual = current.cleanedCaptureDBFS,
              hopNearEnd <= configuration.nearEndThresholdDB,
              hopResidual <= residualLimit else { return (.mixed, confidence) }

        spectrum.learn(bands.window)
        return (.echoOnly, confidence)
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

    func emit(_ tag: SelfEchoTag?) -> SelfEchoTag? {
        guard let tag, let timeline else { return nil }
        return tagRate.admit(tag, sampleRate: timeline.format.sampleRate, limit: configuration.hopsPerSecond)
    }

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
