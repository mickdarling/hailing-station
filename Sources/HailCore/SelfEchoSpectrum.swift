import Accelerate
import Foundation

/// Holds private spectral statistics for one classifier run. macOS and iOS both provide Accelerate.
/// Window checks use the original right-aligned Welch grid. Training uses complete frames within each hop.
final class SelfEchoSpectrum {
    private let configuration: SelfEchoClassifier.Configuration
    private let setup: FFTSetupD
    private let order: vDSP_Length
    private let taper: [Double]
    private let coherenceBins: ClosedRange<Int>
    private let minimumRenderFraction: Double
    private var learned: [SelfEchoBand]?
    private var fit = SelfEchoTransferFit()
    private(set) var impulse: [Double] = []
    private(set) var updateCount = 0

    init?(configuration: SelfEchoClassifier.Configuration) {
        let length = configuration.analysisRate * configuration.welchFrameMilliseconds / 1_000
        let order = vDSP_Length(length.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetupD(order, FFTRadix(kFFTRadix2)) else { return nil }
        self.configuration = configuration
        self.setup = setup
        self.order = order
        taper = (0..<length).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(length - 1)) }
        let range = configuration.coherenceBandHz
        let rate = configuration.analysisRate
        let firstBin = (length * range.lowerBound + rate - 1) / rate
        coherenceBins = firstBin...(length * range.upperBound / rate)
        minimumRenderFraction = pow(10, configuration.minimumBandPowerBelowPeakDB / 10)
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    var hasTransferModel: Bool { learned != nil }

    func reset() {
        learned = nil
        fit = SelfEchoTransferFit()
        impulse = []
        updateCount = 0
    }

    func measure(reference: [Double], capture: [Double]) -> [SelfEchoBand] {
        let length = taper.count
        var bands = Array(repeating: SelfEchoBand(), count: length / 2 + 1)
        for start in frameStarts(sampleCount: reference.count) {
            let renderFFT = transform(reference, start: start)
            let captureFFT = transform(capture, start: start)
            for bin in bands.indices {
                let renderBin = SIMD2(renderFFT.real[bin], renderFFT.imaginary[bin])
                let captureBin = SIMD2(captureFFT.real[bin], captureFFT.imaginary[bin])
                bands[bin].accumulate(render: renderBin, capture: captureBin)
            }
        }
        return bands
    }

    func coherence(_ bands: [SelfEchoBand]) -> Double? {
        let speechBand = bands[coherenceBins]
        guard speechBand.contains(where: { $0.renderPower > 0 && $0.capturePower > 0 }) else { return nil }
        return speechBand.reduce(0) { $0 + $1.coherence } / Double(speechBand.count)
    }

    func nearEndRatioDB(_ bands: [SelfEchoBand]) -> Double? {
        guard let learned else { return nil }
        let minimum = (learned.map(\.renderPower).max() ?? 0) * minimumRenderFraction
        var echo = 0.0
        var error = 0.0
        for bin in bands.indices {
            let prediction = bands[bin].prediction(using: learned[bin], minimumRenderPower: minimum)
            // Interior bins represent both positive and negative frequencies of the real signal.
            let weight = bin == 0 || bin == bands.count - 1 ? 1.0 : 2.0
            echo += weight * prediction.echo
            error += weight * prediction.error
        }
        return echo > 0 ? SelfEchoHop.decibels(error / echo) : nil
    }

    func learn(previous: SelfEchoHop, current: SelfEchoHop, bootstrapFloor: Double?) {
        let first = measure(reference: previous.reference, capture: previous.capture)
        let second = measure(reference: current.reference, capture: current.capture)
        if let floor = bootstrapFloor {
            guard previous.meetsBootstrapFloor(floor, configuration: configuration),
                  current.meetsBootstrapFloor(floor, configuration: configuration),
                  meetsBootstrapCoherence(first), meetsBootstrapCoherence(second) else { return }
        }
        let observed = zip(first, second).map { $0.combined(with: $1) }
        let fraction = updateCount == 0 ? 1 : configuration.transferUpdateFraction
        var updated = learned ?? observed
        if learned != nil {
            for bin in observed.indices {
                updated[bin].updateTransferStatistics(from: observed[bin], fraction: fraction)
            }
        }
        learned = updated
        fit.decay(by: 1 - fraction)
        let starts = frameStarts(sampleCount: current.reference.count)
        fit.accumulate(previous, starts: starts, length: taper.count, weight: fraction)
        fit.accumulate(current, starts: starts, length: taper.count, weight: fraction)
        impulse = fit.impulse()
        updateCount += 1
    }

    func meetsBootstrapCoherence(_ bands: [SelfEchoBand]) -> Bool {
        (coherence(bands) ?? 0) >= configuration.bootstrapCoherence
    }

    private func frameStarts(sampleCount: Int) -> StrideThrough<Int> {
        let last = sampleCount - taper.count
        let step = taper.count / 2
        return stride(from: last % step, through: last, by: step)
    }

    private func transform(_ samples: [Double], start: Int) -> (real: [Double], imaginary: [Double]) {
        var real = taper.indices.map { samples[start + $0] * taper[$0] }
        var imaginary = Array(repeating: 0.0, count: taper.count)
        real.withUnsafeMutableBufferPointer { realBuffer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                guard let realBase = realBuffer.baseAddress, let imaginaryBase = imaginaryBuffer.baseAddress else {
                    return
                }
                var split = DSPDoubleSplitComplex(realp: realBase, imagp: imaginaryBase)
                vDSP_fft_zipD(setup, &split, 1, order, FFTDirection(FFT_FORWARD))
            }
        }
        return (real, imaginary)
    }
}

/// The causal representation of H for sample-domain prediction. Fit the same qualified
/// frames as the Welch estimate, using untapered lagged samples to avoid taper bias.
private struct SelfEchoTransferFit {
    private static let tapCount = 16
    private var gram = Array(repeating: Array(repeating: 0.0, count: SelfEchoTransferFit.tapCount),
                             count: SelfEchoTransferFit.tapCount)
    private var cross = Array(repeating: 0.0, count: SelfEchoTransferFit.tapCount)

    mutating func decay(by weight: Double) {
        for row in cross.indices {
            cross[row] *= weight
            for column in 0...row { gram[row][column] *= weight }
        }
    }

    mutating func accumulate(_ hop: SelfEchoHop, starts: StrideThrough<Int>, length: Int, weight: Double) {
        hop.reference.withUnsafeBufferPointer { render in
            hop.capture.withUnsafeBufferPointer { capture in
                guard let input = render.baseAddress, let output = capture.baseAddress else { return }
                for start in starts {
                    // Every training target and all its predictor samples lie within this frame.
                    let first = start + Self.tapCount - 1
                    let count = vDSP_Length(length - Self.tapCount + 1)
                    accumulateFrame(input: input + first, output: output + first, count: count, weight: weight)
                }
            }
        }
    }

    private mutating func accumulateFrame(
        input: UnsafePointer<Double>, output: UnsafePointer<Double>, count: vDSP_Length, weight: Double
    ) {
        var dot = 0.0
        for row in cross.indices {
            vDSP_dotprD(input - row, 1, output, 1, &dot, count)
            cross[row] += weight * dot
            for column in 0...row {
                vDSP_dotprD(input - row, 1, input - column, 1, &dot, count)
                gram[row][column] += weight * dot
            }
        }
    }

    func impulse() -> [Double] {
        var lower = gram
        var solution = cross
        let loading = gram[0][0] * 1e-8
        // Cholesky factorization and forward substitution.
        for row in cross.indices {
            for column in 0...row {
                let product = (0..<column).reduce(0.0) { $0 + lower[row][$1] * lower[column][$1] }
                let value = gram[row][column] - product
                if row == column {
                    guard value + loading > 0, value.isFinite else { return [] }
                    lower[row][column] = sqrt(value + loading)
                } else {
                    lower[row][column] = value / lower[column][column]
                    solution[row] -= lower[row][column] * solution[column]
                }
            }
            solution[row] /= lower[row][row]
        }
        // Back substitution through the transposed factor.
        for row in cross.indices.reversed() {
            for column in (row + 1)..<cross.count { solution[row] -= lower[column][row] * solution[column] }
            solution[row] /= lower[row][row]
        }
        return solution
    }
}
