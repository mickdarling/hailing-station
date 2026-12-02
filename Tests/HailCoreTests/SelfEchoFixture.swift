import Foundation
import HailCore

struct SelfEchoFixture {
    enum Mode: CaseIterable {
        case frameCanceller, voiceProcessing

        var format: EchoPCMFormat {
            switch self {
            case .frameCanceller: EchoPCMFormat(sampleRate: 48_000, channels: 2)
            case .voiceProcessing: EchoPCMFormat(sampleRate: 16_000, channels: 1)
            }
        }
    }

    enum Content {
        case silence, echo, nearEnd(Double), foreground(Double), foregroundDBFS(Double), wordLikeStopBurst

        var referenceActive: Bool {
            switch self {
            case .silence, .foreground, .foregroundDBFS: false
            default: true
            }
        }
    }

    struct Block {
        let reference: EchoPCMFrame
        let raw: EchoPCMFrame
        let cleaned: EchoPCMFrame
        let mode: Mode

        var route: SelfEchoClassifier.Route {
            switch mode {
            case .frameCanceller: .frameCanceller(raw: raw, readyResidual: cleaned)
            case .voiceProcessing: .voiceProcessing(cleaned: cleaned)
            }
        }
    }

    private static let analysisHop = 1_600
    static let render = (0..<512).map { sample in
        // A repeatable broadband excitation with energy in every coherence bin.
        (6...135).reduce(0.0) { sum, bin in
            let phase = Double(bin * bin) * .pi / 130
            return sum + 850 * sin(2 * .pi * Double(bin * sample) / 512 + phase)
        }
    }
    private static let echo = render.indices.map { echoSample(render, at: $0) }
    /// A synthetic word-like stand-in for "stop", built from harmonics with a smooth envelope.
    private static let wordLikeStopBurst: [Double] = (0..<analysisHop).map { sample in
        let progress = Double(sample) / Double(analysisHop)
        // Keep enough echo in the tapered edges for a local NER measurement above quantization.
        let envelope = 0.45 + 0.55 * pow(sin(.pi * progress), 2)
        let phase = 2 * Double.pi * 175 / 16_000 * Double(sample)
        let harmonics = (2...23).reduce(0.0) { sum, harmonic in
            let order = Double(harmonic)
            return sum + sin(order * phase + 0.19 * order * order) / sqrt(order)
        }
        return 5_500 * envelope * harmonics
    }
    static let quietLeadInHops = 10
    let mode: Mode
    // The low-noise VPIO control puts both cleaned echo and quiet lead-in below -60 dBFS.
    var vpioReplyNoisePowerRatio = 0.001
    var vpioGain = 1.0 / 256
    var hopSize: Int64 { Int64(mode.format.sampleRate / 10) }

    func block(_ hop: Int, _ content: Content) -> Block {
        let start = hop * Self.analysisHop
        let positions = start..<(start + Self.analysisHop)
        let (render, echo) = Self.replySignals(content, positions: positions)
        let ambient = positions.map {
            let time = Double($0) / 16_000
            return sin(2 * .pi * 6_000 * time) + 0.5 * sin(2 * .pi * 6_500 * time)
        }
        let echoRMS = Self.rms(echo)
        let vpioEchoRMS = echoRMS * vpioGain
        let quietRMS = Self.rms(Self.echo) * vpioGain * 1.12
        // Simulate a VPIO route whose residual echo sits at the tracked quiet floor.
        // Distinct spectral support keeps the low noise independent of the speech-like signal.
        let cleanedNoiseRMS = content.referenceActive ? vpioEchoRMS * sqrt(vpioReplyNoisePowerRatio) : quietRMS
        let rawSpeech = speech(content, positions: positions, echoRMS: echoRMS)
        let frameNoise = Self.scaled(ambient, toRMS: 3)
        let vpioNoise = Self.scaled(ambient, toRMS: cleanedNoiseRMS)
        let raw = echo.indices.map { echo[$0] + rawSpeech[$0] + frameNoise[$0] }
        let cleaned: [Double]
        switch mode {
        case .frameCanceller:
            cleaned = echo.indices.map { rawSpeech[$0] + frameNoise[$0] }
        case .voiceProcessing:
            cleaned = echo.indices.map { (echo[$0] + rawSpeech[$0]) * vpioGain + vpioNoise[$0] }
        }
        return Block(reference: frame(render, hop: hop), raw: frame(raw, hop: hop),
                     cleaned: frame(cleaned, hop: hop), mode: mode)
    }

    private func speech(_ content: Content, positions: Range<Int>, echoRMS: Double) -> [Double] {
        let level: Double
        switch content {
        case .nearEnd(let ratioDB): level = echoRMS * pow(10, ratioDB / 20)
        case .foreground(let ratioDB): level = Self.rms(Self.echo) * pow(10, ratioDB / 20)
        case .foregroundDBFS(let levelDBFS): level = Self.pcmRMS(levelDBFS)
        default: return Array(repeating: 0, count: positions.count)
        }
        let source = positions.map { sample in
            let time = Double(sample) / 16_000
            let phase = 2 * .pi * 179 * time + 0.7 * sin(2 * .pi * 3 * time)
            let envelope = 0.85 + 0.15 * sin(2 * .pi * 7 * time)
            let harmonics = (1...8).reduce(0.0) { sum, harmonic in
                sum + sin(Double(harmonic) * phase + 0.27 * Double(harmonic)) / sqrt(Double(harmonic))
            }
            return envelope * harmonics
        }
        return Self.scaled(source, toRMS: level)
    }

    private func frame(_ samples: [Double], hop: Int) -> EchoPCMFrame {
        let format = mode.format
        var interleaved: [Int16] = []
        interleaved.reserveCapacity(Int(hopSize) * format.channels)
        for sample in samples {
            let value = Int16(clamping: Int(sample.rounded()))
            switch mode {
            case .frameCanceller:
                // Each analysis sample occupies three source samples. A stereo side signal
                // cancels on downmix, leaving the mono fixture at the original amplitude.
                for _ in 0..<3 {
                    interleaved.append(Int16(clamping: Int(value) + 13))
                    interleaved.append(Int16(clamping: Int(value) - 13))
                }
            case .voiceProcessing:
                interleaved.append(value)
            }
        }
        return EchoPCMFrame(format: format, startSample: Int64(hop) * hopSize, samples: interleaved)
    }

    private static func rms(_ samples: [Double]) -> Double {
        sqrt(samples.reduce(0.0) { $0 + $1 * $1 } / Double(samples.count))
    }
    private static func pcmRMS(_ levelDBFS: Double) -> Double {
        32_768 * pow(10, levelDBFS / 20)
    }
    private static func scaled(_ samples: [Double], toRMS target: Double) -> [Double] {
        let scale = target / rms(samples)
        return samples.map { $0 * scale }
    }
}

extension SelfEchoFixture {
    private static func replySignals(_ content: Content, positions: Range<Int>) -> ([Double], [Double]) {
        if case .wordLikeStopBurst = content {
            // Blend the next sound into the continuous render over 5 ms before applying the room path.
            let start = positions.lowerBound + render.count
            let continuous = (-8..<analysisHop).map { sample in
                let broadband = render[(start + sample) % render.count]
                guard sample >= 0 else { return broadband }
                let weight = pow(sin(.pi / 2 * min(1, Double(sample) / 80)), 2)
                return broadband + weight * (wordLikeStopBurst[sample] - broadband)
            }
            return (Array(continuous.dropFirst(8)), (8..<continuous.count).map { echoSample(continuous, at: $0) })
        }
        return (positions.map { content.referenceActive ? render[$0 % render.count] : 0 },
                positions.map { content.referenceActive ? echo[$0 % echo.count] : 0 })
    }

    private static func echoSample(_ source: [Double], at sample: Int) -> Double {
        // Three taps, the longest delayed by half a millisecond.
        let count = source.count
        return 0.67 * source[sample] + 0.15 * source[(sample + count - 3) % count]
            - 0.075 * source[(sample + count - 8) % count]
    }

    /// Sets nominal capture levels against a shared RMS so the echo path stays stable across hops.
    func levelControlledBlock(_ hop: Int, _ content: Content, echoDBFS: Double, renderGainDB: Double) -> Block {
        let start = hop * Self.analysisHop
        let positions = start..<(start + Self.analysisHop)
        let (render, roomEcho) = Self.replySignals(content, positions: positions)
        let echoGain = Self.pcmRMS(echoDBFS) / Self.rms(Self.echo)
        let echo = roomEcho.map { $0 * echoGain }
        let speech = speech(content, positions: positions, echoRMS: Self.rms(echo))
        let capture = zip(echo, speech).map(+)
        let cleaned = mode == .voiceProcessing ? capture : speech
        let renderGain = pow(10, renderGainDB / 20)
        return Block(reference: frame(render.map { $0 * renderGain }, hop: hop), raw: frame(capture, hop: hop),
                     cleaned: frame(cleaned, hop: hop), mode: mode)
    }
    func run(count: Int, replyID: (Int) -> String = { _ in "reply_1" }, content: (Int) -> Content) -> [SelfEchoTag] {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        var tags = (0..<count).compactMap { hop in
            let kind = content(hop)
            let block = block(hop, kind)
            return classifier.classify(replyID: kind.referenceActive ? replyID(hop) : nil,
                                       reference: block.reference, route: block.route, alignment: .aligned)
        }
        if let final = classifier.finish() { tags.append(final) }
        return tags
    }
}
