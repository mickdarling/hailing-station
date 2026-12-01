import Foundation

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
        let windowHops = 2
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

struct SelfEchoHop {
    let reference: [Double]
    let capture: [Double]
    let referencePower: Double
    private let residualPower: Double?

    init?(reference: EchoPCMFrame, route: SelfEchoClassifier.Route, count: Int) {
        switch route {
        case .frameCanceller(let raw, let readyResidual):
            guard Self.matches(raw, reference) else { return nil }
            capture = Self.mono(raw, count: count)
            if let readyResidual {
                guard Self.matches(readyResidual, reference) else { return nil }
                residualPower = Self.power(Self.mono(readyResidual, count: count))
            } else {
                residualPower = nil
            }
        case .voiceProcessing(let cleaned):
            guard Self.matches(cleaned, reference) else { return nil }
            capture = Self.mono(cleaned, count: count)
            residualPower = Self.power(capture)
        }
        self.reference = Self.mono(reference, count: count)
        referencePower = Self.power(self.reference)
    }

    func residualDBFS(with other: SelfEchoHop) -> Double? {
        guard let residualPower, let otherPower = other.residualPower else { return nil }
        return Self.decibels((residualPower + otherPower) / 2)
    }

    var cleanedCaptureDBFS: Double? { residualPower.map(Self.decibels) }

    static func decibels(_ power: Double) -> Double {
        10 * log10(power)
    }

    private static func matches(_ frame: EchoPCMFrame, _ reference: EchoPCMFrame) -> Bool {
        frame.format == reference.format && frame.startSample == reference.startSample
            && frame.samples.count == reference.samples.count
    }

    private static func power(_ samples: [Double]) -> Double {
        samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count)
    }

    /// Average channels, then integrate a piecewise-constant source over each destination sample.
    /// This is an area-weighted box resampler with limited stopband attenuation. Each hop is
    /// mapped to exactly 1,600 samples, so fractional source-hop boundaries never accumulate drift.
    private static func mono(_ frame: EchoPCMFrame, count: Int) -> [Double] {
        let channels = frame.format.channels
        let sourceCount = frame.samples.count / channels
        let width = Double(sourceCount) / Double(count)
        let scale = 1 / (32_768 * Double(channels) * width)
        var index = 0
        var sample = downmix(frame.samples[0..<channels])
        return (0..<count).map { destination in
            let end = Double(destination + 1) * width
            var position = Double(destination) * width
            var sum = 0.0
            while position < end {
                let boundary = Double(index + 1)
                let limit = min(end, boundary)
                sum += sample * (limit - position)
                position = limit
                if position == boundary {
                    index += 1
                    if index == sourceCount { break }
                    let offset = index * channels
                    sample = downmix(frame.samples[offset..<(offset + channels)])
                }
            }
            return sum * scale
        }
    }

    private static func downmix(_ group: ArraySlice<Int16>) -> Double {
        group.reduce(0) { $0 + Double($1) }
    }
}
