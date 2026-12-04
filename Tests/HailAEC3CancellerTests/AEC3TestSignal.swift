import Foundation
@testable import HailAEC3Canceller
import HailCore
import Testing

struct AEC3TestSignal {
    let format: EchoPCMFormat
    let reference: [Int16]
    let echo: [Int16]
    let near: [Int16]

    init(rate: Int, channels: Int = 1, seconds: Int, doubleTalk: Bool = false) {
        format = EchoPCMFormat(sampleRate: rate, channels: channels)
        var noise = [Double](repeating: 0, count: channels)
        var seed: UInt32 = 0x1225_abcd
        let sampleCount = rate * seconds * channels
        reference = (0..<sampleCount).map { index in
            seed = 1_664_525 &* seed &+ 1_013_904_223
            let channel = index % channels
            noise[channel] = 0.65 * noise[channel] + 0.35 * (Double(seed >> 16) - 32_768)
            return Int16(noise[channel] * 0.45)
        }
        let render = reference
        let taps = [(80, 0.5), (86, 0.12), (97, 0.04)].map { (rate * $0.0 / 1_000 * channels, $0.1) }
        echo = (0..<sampleCount).map { index in
            Int16(taps.reduce(0.0) { sum, tap in
                index >= tap.0 ? sum + Double(render[index - tap.0]) * tap.1 : sum
            })
        }
        near = (0..<sampleCount).map { index in
            let time = Double(index / channels) / Double(rate) - 10
            return doubleTalk && time >= 0 && time < 3 ? Self.voicedSample(at: time) : 0
        }
    }

    var capture: [Int16] { zip(echo, near).map { $0 + $1 } }

    private static func voicedSample(at time: Double) -> Int16 {
        let phase = 2 * Double.pi * (173 * time + 2 * sin(2 * Double.pi * 0.61 * time))
        let voice = sin(phase) + 0.38 * sin(2 * phase) + 0.49 * sin(4 * phase) + 0.24 * sin(9 * phase)
        let syllables = max(0, sin(2 * Double.pi * 3.2 * time))
        return Int16(5_400 * syllables * voice)
    }

    /// Delivers a different sequence of reference and capture callback sizes. Each position's
    /// reference is submitted before capture, and the input origin is deliberately off the 10 ms grid.
    func run(captureSizes: [Int], renderSizes: [Int], alignedPrefix: Int = 0)
        throws -> (samples: [Int16], latency: Int) {
        let canceller = AEC3EchoCanceller(calls: AEC3NativeCalls(), executor: aec3Inline)
        try canceller.configure(format: format)
        let latency = canceller.outputLatencySamples
        let origin: Int64 = 73
        let input = capture
        let end = input.count / format.channels
        var renderPosition = 0
        var renderIndex = 0
        var output: [Int16] = []
        let aligned = spans(0..<alignedPrefix, sizes: [format.sampleRate / 100])
        let remaining = spans(alignedPrefix..<end, sizes: captureSizes)
        for (index, span) in (aligned + remaining).enumerated() {
            while renderPosition < span.upperBound {
                let renderEnd = min(end, renderPosition + renderSizes[renderIndex % renderSizes.count])
                try canceller.render(reference: frame(reference, span: renderPosition..<renderEnd, origin: origin))
                renderIndex += 1
                renderPosition = renderEnd
            }
            let result = try canceller.process(capture: frame(input, span: span, origin: origin))
            #expect(result.frame.startSample == origin + Int64(output.count / format.channels) - latency)
            #expect(result.frame.format == format)
            #expect(result.frame.samples.count == span.count * format.channels)
            #expect(canceller.outputLatencySamples == latency)
            if index == 0 { #expect(result.diagnostics.requiresMasking) }
            output.append(contentsOf: result.frame.samples)
        }
        return (output, Int(latency))
    }

    func frame(_ pcm: [Int16], span: Range<Int>, origin: Int64 = 0) -> EchoPCMFrame {
        let samples = pcm[(span.lowerBound * format.channels)..<(span.upperBound * format.channels)]
        return EchoPCMFrame(format: format, startSample: origin + Int64(span.lowerBound), samples: Array(samples))
    }

    private func spans(_ interval: Range<Int>, sizes: [Int]) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        var position = interval.lowerBound
        while position < interval.upperBound {
            let next = min(interval.upperBound, position + sizes[spans.count % sizes.count])
            spans.append(position..<next)
            position = next
        }
        return spans
    }
}

@Sendable func aec3Inline(_ work: @escaping @Sendable () -> Void) { work() }
