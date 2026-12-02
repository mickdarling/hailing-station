import Foundation
import HailCore
import Testing

struct SelfEchoClassifierHopTests {
    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func minus49DBFSReferenceAfterSilenceReceivesMixedTag(mode: SelfEchoFixture.Mode) {
        let scenario = UnityScenario(mode: mode, fractional: false)
        let silence = scenario.quiet(scenario.firstProbe)
        let active = scenario.reply(scenario.firstProbe + 1, echoDBFS: -49)
        let tags = scenario.run([silence, active])
        scenario.expect(nil, covering: silence, in: tags)
        scenario.expect(.mixed, covering: active, in: tags)
    }

    @Test func readyCancellerOutputBurstStaysMixedDespiteQuietAverages() {
        let scenario = UnityScenario(mode: .frameCanceller, fractional: false, floorDBFS: -69)
        let clean = scenario.reply(scenario.firstProbe, echoDBFS: -44)
        let span = (2 * scenario.blockSamples)..<(3 * scenario.blockSamples)
        let burst = scenario.readyOutputBurst(in: clean, span: span, dbFS: -57)
        scenario.expect(.echoOnly, covering: clean, in: scenario.run([clean]))
        scenario.expect(.mixed, covering: burst, in: scenario.run([burst]))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func fallingReplyCannotHideNearEnd(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        // Give the VPIO bootstrap enough render energy while keeping the -24 dBFS probe unclipped.
        let scenario = mode == .frameCanceller
            ? Scenario(fixture: fixture, floor: -69, calibrationEcho: -24, renderAnchor: -24)
            : Scenario(fixture: fixture, floor: -68.2, calibrationEcho: -68.7, renderAnchor: -32.4)
        let clean = scenario.reply(scenario.firstProbe, echo: -24)
        let talkOver = scenario.reply(scenario.firstProbe + 1, echo: -44, content: .nearEnd(-20))
        let tags = scenario.tags(probes: [clean, talkOver])
        let speechStart = talkOver.reference.startSample
        if mode == .frameCanceller {
            #expect(tags.contains { $0.classification == .echoOnly && $0.toSample == speechStart })
        }
        scenario.expectMixed(tags, from: speechStart, hops: 1)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, [-30.0, -20, -10, 10, 20, 30])
    func replyLevelStepsCannotHideNearEnd(mode: SelfEchoFixture.Mode, step: Double) {
        let fixture = SelfEchoFixture(mode: mode)
        let scenario = mode == .frameCanceller
            ? Scenario(fixture: fixture, floor: -69, calibrationEcho: -44, renderAnchor: -20)
            : Scenario(fixture: fixture, floor: -69, calibrationEcho: -70, renderAnchor: -43)
        let quieter = mode == .frameCanceller ? -44.0 : -74.0
        let before = quieter + max(0, -step)
        let after = quieter + max(0, step)
        let speechToEcho = quieter - 20 - after
        let clean = scenario.reply(scenario.firstProbe, echo: before)
        let talkOver = (1...3).map {
            scenario.reply(scenario.firstProbe + $0, echo: after, content: .nearEnd(speechToEcho))
        }
        let tags = scenario.tags(probes: [clean] + talkOver)
        scenario.expectMixed(tags, from: clean.reference.startSample + fixture.hopSize, hops: talkOver.count)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func echoOnlySpansCoverOnlyHopsThatPassBothChecks(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let voiceProcessing = mode == .voiceProcessing
        let scenario = Scenario(fixture: fixture, floor: -69, calibrationEcho: voiceProcessing ? -70 : -24,
                                renderAnchor: voiceProcessing ? -43 : -24)
        let nearEndHop = scenario.firstProbe + 2
        let residualHop = scenario.firstProbe + 7
        let end = scenario.firstProbe + 14
        let probes = (scenario.firstProbe..<end).map { hop in
            if hop == nearEndHop {
                // NER exceeds -25 dB. Residual stays below -66 dBFS in both modes.
                return voiceProcessing
                    ? scenario.reply(hop, echo: -78, content: .nearEnd(-17))
                    : scenario.reply(hop, echo: -52, content: .nearEnd(-20))
            }
            let clean = scenario.reply(hop, echo: scenario.calibrationEcho)
            guard hop == residualHop else { return clean }
            // Preserve the clean broadband relationship while the residual exceeds -66 dBFS on this hop.
            if voiceProcessing { return scenario.reply(hop, echo: -65) }
            let residual = scenario.reply(hop, echo: -44, content: .nearEnd(-20)).cleaned
            return SelfEchoFixture.Block(reference: clean.reference, raw: clean.raw, cleaned: residual, mode: mode)
        }
        let tags = scenario.tags(probes: probes)
        let failedStarts = [nearEndHop, residualHop].map { Int64($0) * fixture.hopSize }
        let echoOnly = tags.filter { $0.classification == .echoOnly }
        #expect(echoOnly.contains { $0.toSample == failedStarts[0] })
        #expect(echoOnly.contains { $0.toSample == failedStarts[1] })
        #expect(echoOnly.contains { $0.toSample == Int64(end) * fixture.hopSize })
        for start in failedStarts {
            scenario.expectMixed(tags, from: start, hops: 1)
            #expect(echoOnly.allSatisfy { $0.toSample <= start || $0.fromSample >= start + fixture.hopSize })
        }
        scenario.expectOnlyPassingSubBlocks(in: echoOnly, probes: probes)
    }

    private struct Scenario {
        let fixture: SelfEchoFixture
        let floor: Double
        let calibrationEcho: Double
        let renderAnchor: Double

        var firstProbe: Int { SelfEchoFixture.quietLeadInHops + 10 }

        func reply(_ hop: Int, echo: Double, content: SelfEchoFixture.Content = .echo) -> SelfEchoFixture.Block {
            fixture.levelControlledBlock(hop, content, echoDBFS: echo, renderGainDB: echo - renderAnchor)
        }

        func tags(probes: [SelfEchoFixture.Block]) -> [SelfEchoTag] {
            let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
            let quietHops = SelfEchoFixture.quietLeadInHops
            let calibration = (0..<firstProbe).map {
                $0 < quietHops ? reply($0, echo: calibrationEcho, content: .foregroundDBFS(floor))
                    : reply($0, echo: calibrationEcho)
            }
            var tags = (calibration + probes).enumerated().compactMap { hop, block in
                classifier.classify(replyID: hop < quietHops ? nil : "reply", reference: block.reference,
                                    route: block.route, alignment: .aligned)
            }
            if let tail = classifier.finish() { tags.append(tail) }
            let probeStart = Int64(firstProbe) * fixture.hopSize
            #expect(tags.contains { $0.classification == .echoOnly && $0.toSample <= probeStart })
            return tags
        }

        func expectMixed(_ tags: [SelfEchoTag], from start: Int64, hops: Int) {
            let end = start + Int64(hops) * fixture.hopSize
            let overlap = tags.filter { $0.fromSample < end && $0.toSample > start }
            #expect(overlap.allSatisfy { $0.classification == .mixed })
            let mixedSamples = overlap.reduce(Int64(0)) { $0 + min($1.toSample, end) - max($1.fromSample, start) }
            #expect(mixedSamples == end - start)
        }

        func expectOnlyPassingSubBlocks(in spans: [SelfEchoTag], probes: [SelfEchoFixture.Block]) {
            let hopSize = fixture.hopSize
            for span in spans {
                #expect(span.fromSample.isMultiple(of: hopSize) && span.toSample.isMultiple(of: hopSize))
                for hop in Int(span.fromSample / hopSize)..<Int(span.toSample / hopSize) {
                    let clean = reply(hop, echo: calibrationEcho)
                    let actual = hop < firstProbe ? clean : probes[hop - firstProbe]
                    expectSubBlocks(actual, predictedBy: clean)
                }
            }
        }

        private func expectSubBlocks(_ block: SelfEchoFixture.Block, predictedBy clean: SelfEchoFixture.Block) {
            let voiceProcessing = fixture.mode == .voiceProcessing
            let observed = voiceProcessing ? block.cleaned : block.raw
            let predicted = voiceProcessing ? clean.cleaned : clean.raw
            let count = observed.format.sampleRate / 100 * observed.format.channels
            for start in stride(from: 0, to: observed.samples.count, by: count) {
                let span = start..<min(start + count, observed.samples.count)
                let echo = span.reduce(0.0) { $0 + pow(Double(predicted.samples[$1]), 2) }
                let error = span.reduce(0.0) {
                    $0 + pow(Double(observed.samples[$1]) - Double(predicted.samples[$1]), 2)
                }
                let residual = voiceProcessing ? span.reduce(0.0) { $0 + pow(Double(observed.samples[$1]), 2) } : error
                #expect(echo > 0 && 10 * log10(error / echo) <= -25)
                #expect(10 * log10(residual / (Double(span.count) * 32_768 * 32_768)) <= min(floor + 3, -60))
            }
        }
    }
}
