/// A content-free claim about a half-open span on the capture stream's per-channel sample clock.
public struct SelfEchoTag: Equatable, Sendable {
    public enum Classification: String, Sendable {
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
        let steps = SelfEchoClassifier.Configuration.confidenceSteps
        self.confidence = confidence.map { ($0 * steps).rounded() / steps }
    }

    static func isValidReplyID(_ id: String) -> Bool {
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

        // Placeholder thresholds and tracking for #1225. Calibrate on S0/S4 fixtures.
        let referenceFloorDBFS = -50.0
        let coherenceThreshold = 0.75
        let nearEndThresholdDB = -25.0
        let echoOnlyFloorCeilingDBFS = -60.0
        let residualHeadroomDB = 3.0
        let bootstrapCoherence = 0.90
        let minimumNoiseFloorDBFS = -96.0
        let maximumNoiseFloorDBFS = -50.0
        let noiseFloorWindowSeconds = 5
        let noiseFloorEstablishmentSeconds = 1
        let noiseFloorMinimumHeadroomDB = 3.0
        let noiseFloorRiseDBPerSecond = 1.0
        let minimumBandPowerBelowPeakDB = -60.0
        let transferUpdateFraction = 0.125
        let nearEndConfidenceRangeDB = 15.0
        static let confidenceSteps = 20.0

        let analysisRate = 16_000
        let hopsPerSecond = 10
        let welchFrameMilliseconds = 32
        let coherenceBandHz = 300...3_400
        let warmupHops = 5
        let maximumSpanHops = 5
        var hopSamples: Int { analysisRate / hopsPerSecond }

        public init(enabled: Bool = false) {
            self.enabled = enabled
        }
    }
}

struct SelfEchoNoiseFloor {
    private var levels: [(capture: Double, quiet: Double)] = []
    private var quietHops = 0
    private(set) var establishedDBFS: Double?

    mutating func observe(
        _ captureDBFS: Double?, referenceInactive: Bool, configuration: SelfEchoClassifier.Configuration
    ) {
        let hopsPerSecond = configuration.hopsPerSecond
        let window = configuration.noiseFloorWindowSeconds * hopsPerSecond
        if levels.count == window { levels.removeFirst() }
        let level = captureDBFS.map { max(configuration.minimumNoiseFloorDBFS, $0) } ?? .infinity
        let captureMinimum = levels.reduce(level) { min($0, $1.capture) }

        // A sustained loud foreground signal can itself be the window minimum. Require quiet
        // in absolute terms as well, then require a second of quiet evidence before bootstrap.
        let nearMinimum = level <= captureMinimum + configuration.noiseFloorMinimumHeadroomDB
        let qualified = referenceInactive && level <= configuration.maximumNoiseFloorDBFS && nearMinimum
        levels.append((capture: level, quiet: qualified ? level : .infinity))
        guard qualified else {
            quietHops = 0
            return
        }
        let quietMinimum = levels.reduce(level) { min($0, $1.quiet) }
        let rise = configuration.noiseFloorRiseDBPerSecond / Double(hopsPerSecond)
        if let floor = establishedDBFS {
            establishedDBFS = min(quietMinimum, floor + rise)
        } else {
            quietHops += 1
            if quietHops == configuration.noiseFloorEstablishmentSeconds * hopsPerSecond {
                establishedDBFS = quietMinimum
            }
        }
    }
}
