import Foundation

struct SelfEchoBand {
    var renderPower = 0.0
    var capturePower = 0.0
    var crossReal = 0.0
    var crossImaginary = 0.0

    var coherence: Double {
        let denominator = renderPower * capturePower
        guard denominator > 0 else { return 0 }
        return min(1, (crossReal * crossReal + crossImaginary * crossImaginary) / denominator)
    }

    mutating func accumulate(render: SIMD2<Double>, capture: SIMD2<Double>) {
        renderPower += render.x * render.x + render.y * render.y
        capturePower += capture.x * capture.x + capture.y * capture.y
        // S_mr = M * conjugate(R).
        crossReal += capture.x * render.x + capture.y * render.y
        crossImaginary += capture.y * render.x - capture.x * render.y
    }

    mutating func updateTransferStatistics(from observed: Self, fraction: Double) {
        renderPower += fraction * (observed.renderPower - renderPower)
        crossReal += fraction * (observed.crossReal - crossReal)
        crossImaginary += fraction * (observed.crossImaginary - crossImaginary)
    }

    func combined(with other: Self) -> Self {
        Self(renderPower: renderPower + other.renderPower, capturePower: capturePower + other.capturePower,
             crossReal: crossReal + other.crossReal, crossImaginary: crossImaginary + other.crossImaginary)
    }

    func prediction(using learned: Self, minimumRenderPower: Double) -> (echo: Double, error: Double) {
        guard learned.renderPower > minimumRenderPower else { return (0, capturePower) }
        let real = learned.crossReal / learned.renderPower
        let imaginary = learned.crossImaginary / learned.renderPower
        let predicted = (real * real + imaginary * imaginary) * renderPower
        // E[|M - H R|²] using the window's Welch statistics and earlier hops' H.
        let error = capturePower + predicted - 2 * (real * crossReal + imaginary * crossImaginary)
        return (predicted, max(0, error))
    }
}

struct SelfEchoHop {
    let reference: [Double]
    let capture: [Double]
    let referencePower: Double
    private let residualPower: Double?
    private let nativeReference: [Double]
    private let nativeCapture: [Double]
    private let sampleRate: Int
    private let isVoiceProcessing: Bool

    init?(reference: EchoPCMFrame, route: SelfEchoClassifier.Route, count: Int) {
        sampleRate = reference.format.sampleRate
        nativeReference = Self.downmix(reference)
        let analysisCapture: EchoPCMFrame
        let residual: EchoPCMFrame?
        switch route {
        case .frameCanceller(let raw, let readyResidual):
            analysisCapture = raw
            residual = readyResidual
            isVoiceProcessing = false
        case .voiceProcessing(let cleaned):
            analysisCapture = cleaned
            residual = cleaned
            isVoiceProcessing = true
        }
        guard Self.matches(analysisCapture, reference),
              residual.map({ Self.matches($0, reference) }) ?? true else { return nil }
        nativeCapture = Self.downmix(analysisCapture)
        capture = Self.resample(nativeCapture, count: count)
        residualPower = isVoiceProcessing ? Self.power(capture)
            : residual.map { Self.power(Self.resample(Self.downmix($0), count: count)) }
        self.reference = Self.resample(nativeReference, count: count)
        referencePower = Self.power(self.reference)
    }

    func passesSubBlocks(
        after previous: SelfEchoHop, route: SelfEchoClassifier.Route, impulse: [Double], residualLimit: Double,
        configuration: SelfEchoClassifier.Configuration
    ) -> Bool {
        let blockSize = sampleRate / 100
        guard blockSize > 0, let prediction = predictionPowers(after: previous, impulse: impulse,
                                                                analysisRate: configuration.analysisRate)
        else { return false }
        let output: [Double]
        switch route {
        case .frameCanceller(_, let readyResidual):
            guard let readyResidual else { return false }
            output = Self.downmix(readyResidual)
        case .voiceProcessing:
            output = nativeCapture
        }
        func passes(_ span: Range<Int>) -> Bool {
            let powers = prediction[span].reduce(.zero, +)
            let count = Double(span.count)
            let outputPower = output[span].reduce(0) { $0 + $1 * $1 } / count
            return powers.x > 0 && powers.x.isFinite
                && Self.decibels(powers.y / powers.x) <= configuration.nearEndThresholdDB
                && (isVoiceProcessing || Self.decibels(powers.y / count) <= residualLimit)
                && Self.decibels(outputPower) <= residualLimit
        }
        for start in stride(from: 0, to: nativeCapture.count, by: blockSize) {
            let end = min(start + blockSize, nativeCapture.count)
            guard passes(start..<end) else { return false }
            // Keep the original blocks, including the partial tail. A half-block shift
            // covers bursts up to 4 ms crossing any original boundary, even at the tail.
            if blockSize > 1, end < nativeCapture.count {
                let shifted = start + blockSize / 2
                guard passes(shifted..<min(shifted + blockSize, nativeCapture.count)) else { return false }
            }
        }
        return true
    }

    private func predictionPowers(
        after previous: SelfEchoHop, impulse: [Double], analysisRate: Int
    ) -> [SIMD2<Double>]? {
        let scale = Double(sampleRate) / Double(analysisRate)
        let taps = impulse.enumerated().map { index, coefficient in
            let delay = Double(index) * scale
            let lag = Int(delay)
            return (lag: lag, fraction: delay - Double(lag), coefficient: coefficient)
        }
        let history = previous.nativeReference.suffix((taps.last?.lag ?? 0) + 1)
        guard let last = taps.last, history.count > last.lag else { return nil }
        let render = Array(history) + nativeReference
        return nativeCapture.indices.map { sample in
            let index = history.count + sample
            let predicted = taps.reduce(0.0) { sum, tap in
                let older = render[index - tap.lag - 1]
                let newer = render[index - tap.lag]
                return sum + tap.coefficient * (newer + tap.fraction * (older - newer))
            }
            let difference = nativeCapture[sample] - predicted
            return SIMD2(predicted * predicted, difference * difference)
        }
    }

    func residualDBFS(with other: SelfEchoHop) -> Double? {
        guard let residualPower, let otherPower = other.residualPower else { return nil }
        return Self.decibels((residualPower + otherPower) / 2)
    }

    var cleanedCaptureDBFS: Double? { residualPower.map(Self.decibels) }
    var nativeReferenceDBFS: Double { Self.decibels(Self.power(nativeReference)) }
    func meetsBootstrapFloor(_ floor: Double, configuration: SelfEchoClassifier.Configuration) -> Bool {
        Self.decibels(referencePower) >= configuration.referenceFloorDBFS
            && (cleanedCaptureDBFS ?? .infinity) <= floor
    }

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

    /// Integrate a piecewise-constant source over each destination sample.
    /// This is an area-weighted box resampler with limited stopband attenuation. Each hop is
    /// mapped to exactly 1,600 samples, so fractional source-hop boundaries never accumulate drift.
    private static func resample(_ samples: [Double], count: Int) -> [Double] {
        let sourceCount = samples.count
        guard sourceCount != count else { return samples }
        let width = Double(sourceCount) / Double(count)
        var index = 0
        return (0..<count).map { destination in
            let end = Double(destination + 1) * width
            var position = Double(destination) * width
            var sum = 0.0
            while position < end {
                let boundary = Double(index + 1)
                let limit = min(end, boundary)
                sum += samples[index] * (limit - position)
                position = limit
                if position == boundary {
                    index += 1
                    if index == sourceCount { break }
                }
            }
            return sum / width
        }
    }

    private static func downmix(_ frame: EchoPCMFrame) -> [Double] {
        let channels = frame.format.channels
        let scale = 1 / (32_768 * Double(channels))
        return stride(from: 0, to: frame.samples.count, by: channels).map { start in
            frame.samples[start..<(start + channels)].reduce(0) { $0 + Double($1) } * scale
        }
    }
}
