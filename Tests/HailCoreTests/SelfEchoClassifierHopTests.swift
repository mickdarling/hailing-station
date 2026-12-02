import Foundation
import HailCore
import Testing

struct SelfEchoClassifierHopTests {
    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func minus49DBFSReferenceAfterSilenceReceivesMixedTag(mode: SelfEchoFixture.Mode) {
        let tags = tagsAtReferenceLevels([0, 116], mode: mode)
        let hopSize = Int64(mode.format.sampleRate / 10)
        #expect(tags.first?.fromSample == 6 * hopSize)
        expectMixedCoverage(in: tags, over: (6 * hopSize)..<(7 * hopSize))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func inactiveHopBetweenActiveHopsIsNeverTagged(mode: SelfEchoFixture.Mode) {
        let tags = tagsAtReferenceLevels([116, 92, 116], mode: mode)
        let hopSize = Int64(mode.format.sampleRate / 10)
        #expect(tags.allSatisfy { $0.toSample <= 6 * hopSize || $0.fromSample >= 7 * hopSize })
        expectMixedCoverage(in: tags, over: (5 * hopSize)..<(6 * hopSize))
        expectMixedCoverage(in: tags, over: (7 * hopSize)..<(8 * hopSize))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func fallingReplyCannotHideNearEnd(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let anchor = mode == .frameCanceller ? -24.0 : -32.4
        let clean = fixture.levelControlledBlock(5, .echo, echoDBFS: -24, renderGainDB: -24 - anchor)
        let talkOver = fixture.levelControlledBlock(6, .nearEnd(-20), echoDBFS: -44, renderGainDB: -44 - anchor)
        let tags = run([clean, talkOver], warmup: (0..<5).map { fixture.block($0, .silence) })
        expectMixedCoverage(in: tags, over: clean.reference.startSample..<(7 * fixture.hopSize))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, [-30.0, -20, -10, 10, 20, 30])
    func replyLevelStepsCannotHideNearEnd(mode: SelfEchoFixture.Mode, step: Double) {
        let fixture = SelfEchoFixture(mode: mode)
        let quieter = mode == .frameCanceller ? -44.0 : -74.0
        let renderAnchor = mode == .frameCanceller ? -20.0 : -43.0
        let before = quieter + max(0, -step)
        let after = quieter + max(0, step)
        let speechToEcho = quieter - 20 - after
        let clean = fixture.levelControlledBlock(5, .echo, echoDBFS: before, renderGainDB: before - renderAnchor)
        let talkOver = (6..<9).map {
            fixture.levelControlledBlock($0, .nearEnd(speechToEcho),
                                         echoDBFS: after, renderGainDB: after - renderAnchor)
        }
        let tags = run([clean] + talkOver, warmup: (0..<5).map { fixture.block($0, .silence) })
        expectMixedCoverage(in: tags, over: (5 * fixture.hopSize)..<(9 * fixture.hopSize))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func isolatedQuietNearEndHopStaysMixed(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let level = mode == .frameCanceller ? -52.0 : -78.0
        let gain = mode == .frameCanceller ? -28.0 : -35.0
        let speech = mode == .frameCanceller ? -20.0 : -17.0
        let warmup = (0..<5).map { fixture.block($0, .silence) }
        let probes = (5..<10).map { hop in
            guard hop == 7 else { return fixture.block(hop, .echo) }
            return fixture.levelControlledBlock(hop, .nearEnd(speech), echoDBFS: level, renderGainDB: gain)
        }
        let tags = run(probes, warmup: warmup)
        expectMixedCoverage(in: tags, over: (5 * fixture.hopSize)..<(10 * fixture.hopSize))
    }

    private func tagsAtReferenceLevels(_ levels: [Int16], mode: SelfEchoFixture.Mode) -> [SelfEchoTag] {
        let fixture = SelfEchoFixture(mode: mode)
        let warmup = (0..<5).map { fixture.block($0, .silence) }
        let probes = levels.enumerated().map { offset, amplitude in
            let capture = fixture.block(offset + 5, .nearEnd(0))
            // 116 PCM counts is -49 dBFS to the nearest dB. 92 is -51 dBFS.
            let reference = EchoPCMFrame(format: capture.reference.format, startSample: capture.reference.startSample,
                                         samples: Array(repeating: amplitude, count: capture.reference.samples.count))
            return SelfEchoFixture.Block(reference: reference, raw: capture.raw, cleaned: capture.cleaned, mode: mode)
        }
        return run(probes, warmup: warmup)
    }
}

struct SelfEchoClassifierBurstTests {
    @Test func readyCancellerOutputBurstStaysMixedDespiteQuietAverages() {
        let fixture = BurstFixture(mode: .frameCanceller, fractional: false)
        let clean = fixture.reply(6, echoDBFS: -44)
        let span = (2 * fixture.blockSamples)..<(3 * fixture.blockSamples)
        let residual = fixture.reply(6, echoDBFS: -44, speech: span, burstDBFS: -57).cleaned
        let burst = SelfEchoFixture.Block(reference: clean.reference, raw: clean.raw,
                                         cleaned: residual, mode: .frameCanceller)
        let tags = run([fixture.reply(5, echoDBFS: -44), burst], warmup: fixture.warmup)
        #expect(!tags.contains { $0.classification == .echoOnly })
        expectMixedCoverage(in: tags, over: fixture.span(startingAt: 5, count: 2))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func burstRelativeFourMillisecondOnsetsStayMixedAcrossHop(mode: SelfEchoFixture.Mode) {
        let fixture = BurstFixture(mode: mode, fractional: false)
        let samplesPerMS = fixture.format.sampleRate / 1_000
        let probes = (0...96).flatMap { offset in
            let hop = 5 + 2 * offset
            let burst = (offset * samplesPerMS)..<((offset + 4) * samplesPerMS)
            return [fixture.reply(hop, echoDBFS: -44),
                    fixture.reply(hop + 1, echoDBFS: -44, speech: burst, burstRatioDB: -20)]
        }
        let tags = run(probes, warmup: fixture.warmup)
        expectMixedCoverage(in: tags, over: fixture.span(startingAt: 5, count: probes.count))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, Array(0...10))
    func fourMillisecondOnsetsStayMixed(mode: SelfEchoFixture.Mode, offset: Int) {
        let fixture = BurstFixture(mode: mode, fractional: offset == 10)
        let burstCount = fixture.format.sampleRate * 4 / 1_000
        let onset = offset == 10 ? fixture.hopSamples - burstCount : offset * fixture.blockSamples
        let probes = [fixture.reply(5, echoDBFS: -30),
                      fixture.reply(6, echoDBFS: -44, speech: onset..<(onset + burstCount))]
        let tags = run(probes, warmup: fixture.warmup)
        expectMixedCoverage(in: tags, over: fixture.span(startingAt: 5, count: probes.count))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func nearEndInFinalPartialBlockStaysMixed(mode: SelfEchoFixture.Mode) {
        let fixture = BurstFixture(mode: mode, fractional: true)
        let start = 10 * fixture.blockSamples
        #expect(start < fixture.hopSamples)
        let probes = [fixture.reply(5, echoDBFS: -30),
                      fixture.reply(6, echoDBFS: -44, speech: start..<fixture.hopSamples)]
        let tags = run(probes, warmup: fixture.warmup)
        expectMixedCoverage(in: tags, over: fixture.span(startingAt: 5, count: probes.count))
    }

    private struct BurstFixture {
        let mode: SelfEchoFixture.Mode
        let fractional: Bool

        var format: EchoPCMFormat {
            let base = mode.format
            return EchoPCMFormat(sampleRate: base.sampleRate + (fractional ? 90 : 0), channels: base.channels)
        }

        var hopSamples: Int { format.sampleRate / 10 }
        var blockSamples: Int { format.sampleRate / 100 }

        var warmup: [SelfEchoFixture.Block] {
            (0..<5).map { hop in
                let silence = frame(Array(repeating: 0, count: hopSamples), hop: hop)
                return .init(reference: silence, raw: silence, cleaned: silence, mode: mode)
            }
        }

        func span(startingAt hop: Int, count: Int) -> Range<Int64> {
            Int64(hop * hopSamples)..<Int64((hop + count) * hopSamples)
        }

        func reply(
            _ hop: Int, echoDBFS: Double, speech: Range<Int>? = nil, burstRatioDB: Double? = nil,
            burstDBFS: Double? = nil
        ) -> SelfEchoFixture.Block {
            let rate = Double(format.sampleRate)
            let broadband = SelfEchoFixture.render
            let render = (0..<hopSamples).map { sample in
                let index = Int(Double(hop * hopSamples + sample) * 16_000 / rate) + 70
                return broadband[index % broadband.count]
            }
            let echo = scaled(render, dbFS: echoDBFS)
            var nearEnd = Array(repeating: 0.0, count: hopSamples)
            if let speech {
                let step = 2 * Double.pi * 731 / rate
                let burst = speech.map { sin(step * (Double($0 - speech.lowerBound) + 0.5)) }
                let levelDBFS = burstDBFS ?? burstRatioDB.map { 20 * log10(rms(echo[speech]) / 32_768) + $0 }
                    ?? (-64 + 10 * log10(Double(hopSamples) / Double(speech.count)))
                nearEnd.replaceSubrange(speech, with: scaled(burst, dbFS: levelDBFS))
            }
            let raw = zip(echo, nearEnd).map(+)
            let cleaned = mode == .voiceProcessing ? raw.map { $0 * pow(10, -26.0 / 20) } : nearEnd
            return .init(reference: frame(echo, hop: hop), raw: frame(raw, hop: hop),
                         cleaned: frame(cleaned, hop: hop), mode: mode)
        }

        private func frame(_ mono: [Double], hop: Int) -> EchoPCMFrame {
            let channels = format.channels
            let samples = mono.flatMap { Array(repeating: Int16(clamping: Int($0.rounded())), count: channels) }
            return EchoPCMFrame(format: format, startSample: Int64(hop * hopSamples), samples: samples)
        }

        private func rms(_ samples: some Collection<Double>) -> Double {
            sqrt(samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count))
        }

        private func scaled(_ samples: [Double], dbFS: Double) -> [Double] {
            let gain = 32_768 * pow(10, dbFS / 20) / rms(samples)
            return samples.map { $0 * gain }
        }
    }
}

private func run(_ probes: [SelfEchoFixture.Block], warmup: [SelfEchoFixture.Block]) -> [SelfEchoTag] {
    let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
    var tags = (warmup + probes).compactMap { block in
        classifier.classify(replyID: "reply", reference: block.reference, route: block.route, alignment: .aligned)
    }
    if let tail = classifier.finish() { tags.append(tail) }
    return tags
}
