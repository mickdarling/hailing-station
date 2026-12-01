import HailCore
import Testing

struct SelfEchoClassifierSignalTests {
    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func echoOnlyAfterWarmup(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let tags = fixture.run(count: 40) { $0 < 2 ? .silence : .echo }
        let eligible = Int64(40 - 5) * fixture.hopSize
        let allTagged = tags.reduce(Int64(0)) { $0 + $1.toSample - $1.fromSample }
        let echoOnly = tags.filter { $0.classification == .echoOnly }
            .reduce(Int64(0)) { $0 + $1.toSample - $1.fromSample }
        #expect(tags.first?.fromSample == 5 * fixture.hopSize)
        #expect(allTagged == eligible)
        #expect(Double(echoOnly) / Double(eligible) >= 0.95)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, [0.0, -10.0, -20.0])
    func neverCallsNearEndEchoOnly(mode: SelfEchoFixture.Mode, speechDB: Double) {
        let fixture = SelfEchoFixture(mode: mode)
        let bursts = [8..<16, 20..<29]
        let tags = fixture.run(count: 36) { hop in
            if hop < 2 { return .silence }
            if bursts.contains(where: { $0.contains(hop) }) { return .nearEnd(speechDB) }
            return .echo
        }
        #expect(tags.contains { $0.classification == .echoOnly && $0.toSample <= 8 * fixture.hopSize })
        for hop in bursts.flatMap({ $0 }) {
            let start = Int64(hop) * fixture.hopSize
            let end = start + fixture.hopSize
            let covering = tags.filter { $0.fromSample < end && $0.toSample > start }
            #expect(covering.count == 1)
            #expect(covering.allSatisfy { $0.classification == .mixed })
        }
    }

    @Test func silentReferenceMakesNoClaimEvenWithCaptureEnergy() {
        let fixture = SelfEchoFixture(mode: .frameCanceller)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let tags = (0..<12).compactMap { hop in
            let silent = fixture.block(hop, .silence)
            let voice = fixture.block(hop, .nearEnd(0))
            return classifier.classify(replyID: "reply", reference: silent.reference,
                                       route: voice.route, alignment: .aligned)
        }
        #expect(tags.isEmpty)
        #expect(classifier.finish() == nil)
    }

    @Test func renderSilenceClosesAnEarlierSpan() {
        let fixture = SelfEchoFixture(mode: .frameCanceller)
        let tags = fixture.run(count: 15) { (2..<8).contains($0) ? .echo : .silence }
        #expect(!tags.isEmpty)
        #expect(tags.last?.toSample == 8 * fixture.hopSize)
    }

    @Test func missingReadyResidualStaysMixedWithUnavailableConfidence() {
        let fixture = SelfEchoFixture(mode: .frameCanceller)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let tags = (0..<11).compactMap { hop in
            let block = fixture.block(hop, .echo)
            return classifier.classify(replyID: "reply", reference: block.reference,
                                       route: .frameCanceller(raw: block.raw, readyResidual: nil), alignment: .aligned)
        }
        #expect(tags.count == 1)
        #expect(tags.allSatisfy { $0.classification == .mixed && $0.confidence == nil })
        #expect(classifier.finish()?.classification == .mixed)
    }

    @Test func identicalInputProducesIdenticalTags() {
        let fixture = SelfEchoFixture(mode: .frameCanceller)
        let contents: (Int) -> SelfEchoFixture.Content = { hop in
            if hop < 2 { return .silence }
            return (8..<13).contains(hop) ? .nearEnd(-20) : .echo
        }
        let first = fixture.run(count: 23, content: contents)
        let second = fixture.run(count: 23, content: contents)
        #expect(!first.isEmpty)
        #expect(first == second)
    }

    @Test func zeroCaptureBandPowerMakesCoherenceUnavailableAfterLearning() {
        let fixture = SelfEchoFixture(mode: .frameCanceller)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        var tags = (0..<17).compactMap { hop in
            let block = fixture.block(hop, hop < 2 ? .silence : .echo)
            let silent = EchoPCMFrame(format: block.raw.format, startSample: block.raw.startSample,
                                      samples: Array(repeating: 0, count: block.raw.samples.count))
            return classifier.classify(replyID: "reply", reference: block.reference,
                                       route: .frameCanceller(raw: hop < 10 ? block.raw : silent,
                                                              readyResidual: block.cleaned), alignment: .aligned)
        }
        if let tail = classifier.finish() { tags.append(tail) }
        #expect(tags.contains { $0.classification == .echoOnly })
        #expect(tags.last?.classification == .mixed)
        #expect(tags.last?.confidence == nil)
        #expect(tags.last?.toSample == 17 * fixture.hopSize)
    }
}
