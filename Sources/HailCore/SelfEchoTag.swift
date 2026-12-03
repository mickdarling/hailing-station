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

struct SelfEchoTimeline {
    let format: EchoPCMFormat
    let isVoiceProcessing: Bool
    private(set) var end: Int64
    private var phase = 0
    private let warmupEnd: Int64?

    init(format: EchoPCMFormat, isVoiceProcessing: Bool, end: Int64,
         configuration: SelfEchoClassifier.Configuration) {
        self.format = format
        self.isVoiceProcessing = isVoiceProcessing
        self.end = end
        let hops = configuration.hopsPerSecond
        let rate = format.sampleRate
        // A fractional sample at the warm-up boundary still belongs to warm-up.
        let warmupHops = configuration.warmupHops
        let duration = rate / hops * warmupHops + (rate % hops * warmupHops + hops - 1) / hops
        let (cutoff, overflow) = end.addingReportingOverflow(Int64(duration))
        warmupEnd = overflow ? nil : cutoff
    }

    func eligibleStart(before nextEnd: Int64) -> Int64? {
        guard let warmupEnd else { return nil }
        let start = max(warmupEnd, end)
        return start < nextEnd ? start : nil
    }

    mutating func advance(to nextEnd: Int64, configuration: SelfEchoClassifier.Configuration) -> Bool {
        let hops = configuration.hopsPerSecond
        let nextPhase = phase + format.sampleRate % hops
        // Round up beyond warm-up so any ten-hop stride from an eligible start is at least one second,
        // including when the first start was clipped up to the warm-up boundary.
        let rounding = warmupEnd.map { end >= $0 } == true ? hops - 1 : 0
        let carry = (nextPhase + rounding) / hops
        let count = format.sampleRate / hops + carry
        guard nextEnd - end == count else { return false }
        phase = nextPhase - carry * hops
        end = nextEnd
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
