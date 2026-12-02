import Accelerate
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

    func prediction(using learned: Self, minimumRenderPower: Double) -> (echo: Double, error: Double) {
        guard learned.renderPower > minimumRenderPower else { return (0, capturePower) }
        let real = learned.crossReal / learned.renderPower
        let imaginary = learned.crossImaginary / learned.renderPower
        let predicted = (real * real + imaginary * imaginary) * renderPower
        // E[|M - H R|²] using the current hop's Welch statistics and earlier hops' H.
        let error = capturePower + predicted - 2 * (real * crossReal + imaginary * crossImaginary)
        return (predicted, max(0, error))
    }
}

/// Holds private spectral statistics for one classifier run. macOS and iOS both provide Accelerate.
/// Per active hop this performs 22 length-512 FFTs and accumulates 11 × 257 bins for the window
/// and 5 × 257 for the tagged hop. Resampling adds O(input PCM count + 1,600) work per supplied stream.
final class SelfEchoSpectrum {
    private let configuration: SelfEchoClassifier.Configuration
    private let setup: FFTSetupD
    private let order: vDSP_Length
    private let taper: [Double]
    private let coherenceBins: ClosedRange<Int>
    private let minimumRenderFraction: Double
    private var learned: [SelfEchoBand]?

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

    func reset() { learned = nil }

    func measure(previous: SelfEchoHop, current: SelfEchoHop) -> (window: [SelfEchoBand], hop: [SelfEchoBand]) {
        let reference = previous.reference + current.reference
        let capture = previous.capture + current.capture
        let length = taper.count
        let last = reference.count - length
        let step = length / 2
        let count = length / 2 + 1
        var window = Array(repeating: SelfEchoBand(), count: count)
        var hop = Array(repeating: SelfEchoBand(), count: count)
        // Right-align complete Welch frames with the end shared by the window and hop.
        // Only frames entirely inside the tagged hop contribute to its NER.
        for start in stride(from: last % step, through: last, by: step) {
            let renderFFT = transform(reference, start: start)
            let captureFFT = transform(capture, start: start)
            let insideHop = start >= previous.reference.count
            for bin in window.indices {
                let renderBin = SIMD2(renderFFT.real[bin], renderFFT.imaginary[bin])
                let captureBin = SIMD2(captureFFT.real[bin], captureFFT.imaginary[bin])
                window[bin].accumulate(render: renderBin, capture: captureBin)
                if insideHop { hop[bin].accumulate(render: renderBin, capture: captureBin) }
            }
        }
        return (window, hop)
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

    func learn(_ bands: [SelfEchoBand]) {
        if learned == nil {
            learned = bands
            return
        }
        for bin in bands.indices {
            learned?[bin].updateTransferStatistics(from: bands[bin], fraction: configuration.transferUpdateFraction)
        }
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
