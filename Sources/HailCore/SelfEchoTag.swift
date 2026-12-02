/// A content-free claim about a half-open span on the capture stream's per-channel sample clock.
public struct SelfEchoTag: Equatable, Sendable {
    public enum Classification: String, Sendable {
        /// Contract-v1 value reserved for future classification. The current classifier emits only mixed.
        case echoOnly = "echo_only"
        case mixed
    }

    public let replyID: String
    public let fromSample: Int64
    public let toSample: Int64
    public let classification: Classification
    public let confidence: Double?

    public init?(
        replyID: String, fromSample: Int64, toSample: Int64, classification: Classification, confidence: Double?
    ) {
        guard Self.isValidReplyID(replyID), fromSample >= 0, toSample > fromSample else { return nil }
        if let confidence, !(0...1).contains(confidence) { return nil }
        self.replyID = replyID
        self.fromSample = fromSample
        self.toSample = toSample
        self.classification = classification
        let steps = 20.0
        self.confidence = confidence.map { ($0 * steps).rounded() / steps }
    }

    private static func isValidReplyID(_ id: String) -> Bool {
        let bytes = id.utf8
        // Limit the scan even when validating an untrusted id.
        return !bytes.isEmpty && bytes.prefix(65).count <= 64 && bytes.allSatisfy {
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 95: true
            default: false
            }
        }
    }
}

struct SelfEchoTagRate {
    private var recentStarts: [Int64] = []

    mutating func admit(_ tag: SelfEchoTag, sampleRate: Int, limit: Int) -> SelfEchoTag? {
        var admitted = tag
        if recentStarts.count == limit, let oldest = recentStarts.first {
            // Enforce the cap in every half-open capture-clock second. A clipped warm-up
            // start can be a sample later than the corresponding hop boundary one second later.
            if tag.fromSample - oldest < Int64(sampleRate) {
                let (start, overflow) = oldest.addingReportingOverflow(Int64(sampleRate))
                guard !overflow, let clipped = SelfEchoTag(replyID: tag.replyID, fromSample: start,
                                                            toSample: tag.toSample,
                                                            classification: tag.classification,
                                                            confidence: tag.confidence) else { return nil }
                admitted = clipped
            }
            recentStarts.removeFirst()
        }
        recentStarts.append(admitted.fromSample)
        return admitted
    }
}

struct SelfEchoTimeline {
    let format: EchoPCMFormat
    let isVoiceProcessing: Bool
    private(set) var end: Int64
    private var warmupHops = 0
    private var phase = 0
    private let start: Int64

    init(format: EchoPCMFormat, isVoiceProcessing: Bool, end: Int64) {
        self.format = format
        self.isVoiceProcessing = isVoiceProcessing
        self.end = end
        start = end
    }

    func eligibleStart(configuration: SelfEchoClassifier.Configuration) -> Int64? {
        guard warmupHops == configuration.warmupHops else { return nil }
        let hops = configuration.hopsPerSecond
        let rate = format.sampleRate
        // A fractional sample at the warm-up boundary still belongs to warm-up.
        let duration = rate / hops * warmupHops + (rate % hops * warmupHops + hops - 1) / hops
        let (warmupEnd, overflow) = start.addingReportingOverflow(Int64(duration))
        return overflow ? nil : max(warmupEnd, end)
    }

    mutating func advance(to nextEnd: Int64, configuration: SelfEchoClassifier.Configuration) -> Bool {
        let hops = configuration.hopsPerSecond
        let nextPhase = phase + format.sampleRate % hops
        let count = format.sampleRate / hops + nextPhase / hops
        guard nextEnd - end == count else { return false }
        phase = nextPhase % hops
        end = nextEnd
        warmupHops = min(warmupHops + 1, configuration.warmupHops)
        return true
    }

    func spanLimit(configuration: SelfEchoClassifier.Configuration) -> Int64 {
        let hops = configuration.hopsPerSecond
        let span = configuration.maximumSpanHops
        return Int64(format.sampleRate / hops * span + format.sampleRate % hops * span / hops)
    }
}

extension SelfEchoClassifier {
    public struct Configuration: Sendable {
        public let enabled: Bool

        let referenceFloorPower = 1e-5 // -50 dBFS in full-scale-normalized mean square power.
        let hopsPerSecond = 10
        let warmupHops = 5
        let maximumSpanHops = 5

        public init(enabled: Bool = false) {
            self.enabled = enabled
        }
    }
}
