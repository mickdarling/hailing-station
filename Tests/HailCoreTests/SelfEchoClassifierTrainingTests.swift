import Foundation
import Testing
@testable import HailCore

struct SelfEchoClassifierTrainingTests {
    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func burstRelativeFourMillisecondOnsetsStayMixedAcrossHop(mode: SelfEchoFixture.Mode) {
        let scenario = UnityScenario(mode: mode, fractional: false, floorDBFS: -69,
                                     calibrationEchoDBFS: -44, vpioGainDB: -26)
        let samplesPerMS = scenario.format.sampleRate / 1_000
        let offsets = 0...96
        let probes = offsets.map { offset in
            let burst = (offset * samplesPerMS)..<((offset + 4) * samplesPerMS)
            return scenario.reply(scenario.firstProbe + 2 * offset + 1,
                                  echoDBFS: -44, speech: burst, burstRatioDB: -20)
        }
        let clean = (0..<(2 * offsets.count)).map { scenario.reply(scenario.firstProbe + $0, echoDBFS: -44) }
        let cleanTags = scenario.run(clean)
        for block in clean { scenario.expect(.echoOnly, covering: block, in: cleanTags) }
        // Each burst follows a clean hop, with one calibration per run.
        let tags = scenario.run(probes.enumerated().flatMap { [clean[2 * $0.offset], $0.element] })
        for block in probes { scenario.expect(.mixed, covering: block, in: tags) }
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, Array(0...10))
    func fourMillisecondOnsetsStayMixed(mode: SelfEchoFixture.Mode, offset: Int) {
        let scenario = UnityScenario(mode: mode, fractional: offset == 10)
        let burstCount = scenario.format.sampleRate * 4 / 1_000
        // The trailing placement ends inside the fractional hop's final partial block.
        let onset = offset == 10 ? scenario.hopSamples - burstCount : offset * scenario.blockSamples
        let burst = onset..<(onset + burstCount)
        let loud = scenario.reply(scenario.firstProbe, echoDBFS: -30)
        let afterDrop = scenario.reply(scenario.firstProbe + 1, echoDBFS: -44)
        let talkOver = scenario.reply(scenario.firstProbe + 1, echoDBFS: -44, speech: burst)
        // Give the VPIO control two quieter hops while still probing talk-over at the drop.
        let vpio = mode == .voiceProcessing
        let clean = vpio ? scenario.reply(scenario.firstProbe + 2, echoDBFS: -44) : afterDrop
        let control = scenario.run(vpio ? [loud, afterDrop, clean] : [loud, clean])
        let tags = scenario.run([loud, talkOver])
        scenario.expect(.echoOnly, covering: clean, in: control)
        scenario.expect(.echoOnly, covering: loud, in: tags)
        scenario.expect(.mixed, covering: talkOver, in: tags)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func finalPartialSubBlockIsMeasured(mode: SelfEchoFixture.Mode) {
        let scenario = UnityScenario(mode: mode, fractional: true)
        let start = 10 * scenario.blockSamples
        #expect(start < scenario.hopSamples)
        let loud = scenario.reply(scenario.firstProbe, echoDBFS: -30)
        let clean = scenario.reply(scenario.firstProbe + 1, echoDBFS: -44)
        let talkOver = scenario.reply(scenario.firstProbe + 1, echoDBFS: -44, speech: start..<scenario.hopSamples)
        scenario.expect(.echoOnly, covering: clean, in: scenario.run([loud, clean]))
        scenario.expect(.mixed, covering: talkOver, in: scenario.run([loud, talkOver]))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func mixedAndUntaggedHopsNeverUpdateTransfer(mode: SelfEchoFixture.Mode) {
        let scenario = UnityScenario(mode: mode, fractional: false)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        var tags = scenario.calibrate(classifier)
        let count = classifier.transferUpdateCount
        #expect(count > 1)

        let wholeHop = 0..<scenario.hopSamples
        let quieter = scenario.reply(scenario.firstProbe, echoDBFS: -44, speech: wholeHop)
        let loud = scenario.reply(scenario.firstProbe + 1, echoDBFS: -30)
        let untagged = scenario.reply(scenario.firstProbe + 2, echoDBFS: -44, speech: wholeHop)
        let afterUntagged = scenario.reply(scenario.firstProbe + 3, echoDBFS: -30)
        let later = scenario.reply(scenario.firstProbe + 4, echoDBFS: -44, speech: wholeHop)
        for block in [quieter, loud, untagged, afterUntagged, later] {
            let replyID = block.reference.startSample == untagged.reference.startSample ? nil : "reply"
            if let tag = scenario.submit(block, to: classifier, replyID: replyID) { tags.append(tag) }
            #expect(classifier.transferUpdateCount == count)
        }
        if let tail = classifier.finish() { tags.append(tail) }
        scenario.expect(.mixed, covering: quieter, in: tags)
        scenario.expect(.echoOnly, covering: loud, in: tags)
        scenario.expect(nil, covering: untagged, in: tags)
        scenario.expect(.echoOnly, covering: afterUntagged, in: tags)
        scenario.expect(.mixed, covering: later, in: tags)
    }
}

struct UnityScenario {
    let mode: SelfEchoFixture.Mode
    let fractional: Bool
    var floorDBFS = -63.0
    var calibrationEchoDBFS = -37.0
    var vpioGainDB = -31.0
    let firstProbe = 20

    var format: EchoPCMFormat {
        let base = mode.format
        return EchoPCMFormat(sampleRate: base.sampleRate + (fractional ? 90 : 0), channels: base.channels)
    }
    var hopSamples: Int { format.sampleRate / 10 }
    var blockSamples: Int { format.sampleRate / 100 }

    func reply(
        _ hop: Int, echoDBFS: Double, speech: Range<Int>? = nil, burstRatioDB: Double? = nil
    ) -> SelfEchoFixture.Block {
        let rate = Double(format.sampleRate)
        let broadband = SelfEchoFixture.render
        // Keep the fractional clean control's nine-sample tail above PCM quantization.
        let render = (0..<hopSamples).map { sample in
            let index = Int(Double(hop * hopSamples + sample) * 16_000 / rate) + 70
            return broadband[index % broadband.count]
        }
        let echo = scaled(render, dbFS: echoDBFS)
        var nearEnd = Array(repeating: 0.0, count: hopSamples)
        if let speech {
            let burst = tone(speech)
            let burstDBFS = burstRatioDB.map { 20 * log10(rms(echo[speech]) / 32_768) + $0 }
                ?? (-64 + 10 * log10(Double(hopSamples) / Double(speech.count)))
            nearEnd.replaceSubrange(speech, with: scaled(burst, dbFS: burstDBFS))
        }
        let raw = zip(echo, nearEnd).map(+)
        // VPIO simulates an attenuated version of the same echo and near-end signals.
        let cleaned = mode == .voiceProcessing ? raw.map { $0 * pow(10, vpioGainDB / 20) } : nearEnd
        return .init(reference: frame(echo, hop: hop), raw: frame(raw, hop: hop),
                     cleaned: frame(cleaned, hop: hop), mode: mode)
    }

    func quiet(_ hop: Int) -> SelfEchoFixture.Block {
        let rms = 32_768 * pow(10, floorDBFS / 20)
        let low = rms.rounded(.down)
        // Mix adjacent PCM levels so rounding a single constant cannot shift the floor.
        let highFraction = (rms * rms - low * low) / (2 * low + 1)
        let highCount = Int((Double(hopSamples) * highFraction).rounded())
        let quiet = frame((0..<hopSamples).map { $0 < highCount ? low + 1 : low }, hop: hop)
        let silence = frame(Array(repeating: 0, count: hopSamples), hop: hop)
        return .init(reference: silence, raw: quiet, cleaned: quiet, mode: mode)
    }

    func readyOutputBurst(in block: SelfEchoFixture.Block, span: Range<Int>, dbFS: Double) -> SelfEchoFixture.Block {
        var output = Array(repeating: 0.0, count: hopSamples)
        output.replaceSubrange(span, with: scaled(tone(span), dbFS: dbFS))
        let cleaned = frame(output, hop: Int(block.reference.startSample) / hopSamples)
        return .init(reference: block.reference, raw: block.raw, cleaned: cleaned, mode: mode)
    }

    func submit(_ block: SelfEchoFixture.Block, to classifier: SelfEchoClassifier, replyID: String?) -> SelfEchoTag? {
        classifier.classify(replyID: replyID, reference: block.reference, route: block.route, alignment: .aligned)
    }

    func calibrate(_ classifier: SelfEchoClassifier) -> [SelfEchoTag] {
        let quietHops = SelfEchoFixture.quietLeadInHops
        return (0..<firstProbe).compactMap { hop in
            if hop >= quietHops {
                return submit(reply(hop, echoDBFS: calibrationEchoDBFS), to: classifier, replyID: "reply")
            }
            return submit(quiet(hop), to: classifier, replyID: nil)
        }
    }

    func run(_ probes: [SelfEchoFixture.Block]) -> [SelfEchoTag] {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        var tags = calibrate(classifier)
        tags += probes.compactMap { submit($0, to: classifier, replyID: "reply") }
        if let tail = classifier.finish() { tags.append(tail) }
        return tags
    }

    func expect(
        _ classification: SelfEchoTag.Classification?, covering block: SelfEchoFixture.Block, in tags: [SelfEchoTag]
    ) {
        let start = block.reference.startSample
        let end = start + Int64(hopSamples)
        let overlapping = tags.filter { $0.fromSample < end && $0.toSample > start }
        guard let classification else {
            #expect(overlapping.isEmpty)
            return
        }
        #expect(overlapping.allSatisfy { $0.classification == classification })
        #expect(overlapping.reduce(0) { $0 + min($1.toSample, end) - max($1.fromSample, start) } == end - start)
    }

    private func frame(_ mono: [Double], hop: Int) -> EchoPCMFrame {
        let channels = format.channels
        let samples = mono.flatMap { Array(repeating: Int16(clamping: Int($0.rounded())), count: channels) }
        return EchoPCMFrame(format: format, startSample: Int64(hop * hopSamples), samples: samples)
    }

    private func tone(_ span: Range<Int>) -> [Double] {
        let step = 2 * Double.pi * 731 / Double(format.sampleRate)
        return span.map { sin(step * (Double($0 - span.lowerBound) + 0.5)) }
    }

    private func rms(_ samples: some Collection<Double>) -> Double {
        sqrt(samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count))
    }

    private func scaled(_ samples: [Double], dbFS: Double) -> [Double] {
        let gain = 32_768 * pow(10, dbFS / 20) / rms(samples)
        return samples.map { $0 * gain }
    }
}
