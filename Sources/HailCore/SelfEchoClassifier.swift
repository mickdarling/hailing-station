/// A tag-only worker for one capture run. Use a single serial owner, off the audio thread.
public final class SelfEchoClassifier {
    public enum Alignment: Sendable {
        case aligned, masked, uncertain
    }
    public enum Route: Sendable {
        /// Supply raw capture and, if ready, cleaned output for the same span.
        case frameCanceller(raw: EchoPCMFrame, readyResidual: EchoPCMFrame?)
        /// Supply cleaned capture from a qualified, running voice processing graph.
        case voiceProcessing(cleaned: EchoPCMFrame)

        fileprivate var isVoiceProcessing: Bool {
            if case .voiceProcessing = self { return true }
            return false
        }

        fileprivate func matches(_ reference: EchoPCMFrame) -> Bool {
            func matchesSpan(_ frame: EchoPCMFrame) -> Bool {
                frame.format == reference.format && frame.startSample == reference.startSample
                    && frame.samples.count == reference.samples.count
            }
            switch self {
            case .frameCanceller(let raw, let readyResidual):
                return matchesSpan(raw) && (readyResidual.map(matchesSpan) ?? true)
            case .voiceProcessing(let cleaned):
                return matchesSpan(cleaned)
            }
        }
    }
    private let configuration: Configuration
    private var enabled: Bool
    private var timeline: SelfEchoTimeline?
    private var pending: SelfEchoTag?
    private var tagRate = SelfEchoTagRate()

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        enabled = configuration.enabled
    }

    /// Disabling discards run state. Enabling starts a fresh capture run.
    public func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        reset()
    }

    /// Discards pending tags and restarts warm-up. Call this when the physical route changes, even if
    /// it keeps the same mode and format. A mode change, format change or clock discontinuity also resets.
    public func reset() {
        timeline = nil
        pending = nil
        tagRate = SelfEchoTagRate()
    }

    /// Submit one 100 ms block. Every usable frame must match the reference's format and span.
    /// At rates with fractional hop sizes, use boundaries floor(n × rate / 10) relative to the run start.
    /// The reference supplies the capture clock even for masked blocks, whose sample values are ignored.
    /// Use nil replyID when the reference does not belong to a reply.
    ///
    /// A returned tag may cover earlier hops when a gap or reply change closes their span.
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
        guard alignment == .aligned, let start = eligibleStart, let replyID, route.matches(reference),
              referenceIsActive(reference) else {
            return emit(append(nil))
        }
        // echo_only is deferred to a v2 calibrated on S0 lab recordings.
        // Until then every active, aligned hop that passes the gates is mixed to preserve possible near-end speech.
        let tag = SelfEchoTag(replyID: replyID, fromSample: start, toSample: end, classification: .mixed,
                              confidence: nil)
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
        guard timeline?.advance(to: end, configuration: configuration) == true else {
            reset()
            return nil
        }
        return eligibleStart
    }

    private func referenceIsActive(_ reference: EchoPCMFrame) -> Bool {
        let channels = reference.format.channels
        let samples = reference.samples
        let scale = 1 / (32_768 * Double(channels))
        var totalPower = 0.0
        for start in stride(from: 0, to: samples.count, by: channels) {
            let mono = samples[start..<(start + channels)].reduce(0) { $0 + Double($1) } * scale
            totalPower += mono * mono
        }
        let meanPower = totalPower / Double(samples.count / channels)
        return meanPower >= configuration.referenceFloorPower
    }
}

private extension SelfEchoClassifier {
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
        pending = SelfEchoTag(replyID: tag.replyID, fromSample: old.fromSample, toSample: tag.toSample,
                              classification: tag.classification, confidence: nil)
        if tag.toSample - old.fromSample == limit {
            defer { pending = nil }
            return pending
        }
        return nil
    }
}
