import Foundation
import Testing
@testable import HailCore

struct SelfEchoClassifierTrainingTests {
    @Test(arguments: SelfEchoFixture.Mode.allCases, Array(0...10))
    func fourMillisecondOnsetsStayMixed(mode: SelfEchoFixture.Mode, offset: Int) {
        let scenario = UnityScenario(mode: mode, fractional: offset == 10)
        let burstCount = scenario.format.sampleRate * 4 / 1_000
        // The trailing placement ends inside the fractional hop's final partial block.
        let onset = offset == 10 ? scenario.hopSamples - burstCount : offset * scenario.blockSamples
        let burst = onset..<(onset + burstCount)
        let loud = scenario.reply(scenario.firstProbe, echoDBFS: -30)
        let clean = scenario.reply(scenario.firstProbe + 1, echoDBFS: -44)
        let talkOver = scenario.reply(scenario.firstProbe + 1, echoDBFS: -44, speech: burst)
        let control = scenario.run([loud, clean])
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

private struct UnityScenario {
    let mode: SelfEchoFixture.Mode
    let fractional: Bool
    let firstProbe = 20

    var format: EchoPCMFormat {
        let base = mode.format
        return EchoPCMFormat(sampleRate: base.sampleRate + (fractional ? 90 : 0), channels: base.channels)
    }
    var hopSamples: Int { format.sampleRate / 10 }
    var blockSamples: Int { format.sampleRate / 100 }

    func reply(_ hop: Int, echoDBFS: Double, speech: Range<Int>? = nil) -> SelfEchoFixture.Block {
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
            let burst = speech.map { sin(2 * .pi * 731 * (Double($0 - speech.lowerBound) + 0.5) / rate) }
            let burstDBFS = -64 + 10 * log10(Double(hopSamples) / Double(speech.count))
            nearEnd.replaceSubrange(speech, with: scaled(burst, dbFS: burstDBFS))
        }
        let raw = zip(echo, nearEnd).map(+)
        // VPIO simulates an attenuated version of the same echo and near-end signals.
        let cleaned = mode == .voiceProcessing ? raw.map { $0 * pow(10, -31.0 / 20) } : nearEnd
        return .init(reference: frame(echo, hop: hop), raw: frame(raw, hop: hop),
                     cleaned: frame(cleaned, hop: hop), mode: mode)
    }

    func submit(_ block: SelfEchoFixture.Block, to classifier: SelfEchoClassifier, replyID: String?) -> SelfEchoTag? {
        classifier.classify(replyID: replyID, reference: block.reference, route: block.route, alignment: .aligned)
    }

    func calibrate(_ classifier: SelfEchoClassifier) -> [SelfEchoTag] {
        let quietHops = SelfEchoFixture.quietLeadInHops
        return (0..<firstProbe).compactMap { hop in
            if hop >= quietHops { return submit(reply(hop, echoDBFS: -37), to: classifier, replyID: "reply") }
            let quiet = frame(Array(repeating: 32_768 * pow(10, -63.0 / 20), count: hopSamples), hop: hop)
            let silence = frame(Array(repeating: 0, count: hopSamples), hop: hop)
            return submit(.init(reference: silence, raw: quiet, cleaned: quiet, mode: mode), to: classifier,
                          replyID: nil)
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

    private func scaled(_ samples: [Double], dbFS: Double) -> [Double] {
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count))
        let gain = 32_768 * pow(10, dbFS / 20) / rms
        return samples.map { $0 * gain }
    }
}
