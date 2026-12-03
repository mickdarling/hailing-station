import HailCore
import Testing

struct SelfEchoClassifierSignalTests {
    private let quietHops = SelfEchoFixture.quietLeadInHops

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func cleanEchoIsAlwaysMixedAfterWarmup(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let replyHops = 45
        let tags = fixture.run(count: quietHops + replyHops) { $0 < quietHops ? .silence : .echo }
        let start = Int64(quietHops) * fixture.hopSize
        let end = start + Int64(replyHops) * fixture.hopSize
        #expect(tags.first?.fromSample == start)
        #expect(tags.last?.toSample == end)
        expectMixedCoverage(in: tags, over: start..<end)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, [0.0, -10.0, -20.0])
    func neverCallsNearEndEchoOnly(mode: SelfEchoFixture.Mode, speechDB: Double) {
        let fixture = SelfEchoFixture(mode: mode)
        let bursts = [(quietHops + 6)..<(quietHops + 14), (quietHops + 18)..<(quietHops + 27)]
        let tags = fixture.run(count: quietHops + 34) { hop in
            if hop < quietHops { return .silence }
            if bursts.contains(where: { $0.contains(hop) }) { return .nearEnd(speechDB) }
            return .echo
        }
        for hop in bursts.flatMap({ $0 }) {
            let start = Int64(hop) * fixture.hopSize
            let end = start + fixture.hopSize
            let covering = tags.filter { $0.fromSample < end && $0.toSample > start }
            #expect(covering.count == 1)
            expectMixedCoverage(in: tags, over: start..<end)
        }
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, [2, 12])
    func foregroundBeforeReplyNeverMakesTalkOverEchoOnly(mode: SelfEchoFixture.Mode, foregroundHops: Int) {
        let fixture = SelfEchoFixture(mode: mode, vpioReplyNoisePowerRatio: 0, vpioGain: 1.0 / 64)
        let talkOverStart = foregroundHops + 5
        let end = talkOverStart + 12
        let tags = fixture.run(count: end) { hop in
            if hop < foregroundHops { return .foreground(5) }
            return hop < talkOverStart ? .echo : .nearEnd(-20)
        }
        #expect(!tags.contains { $0.classification == .echoOnly })
        let talkOverSample = Int64(talkOverStart) * fixture.hopSize
        expectMixedCoverage(in: tags, over: talkOverSample..<(Int64(end) * fixture.hopSize))
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func echoedSyntheticWordLikeStopBurstIsMixed(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode, vpioReplyNoisePowerRatio: 0)
        let stop = quietHops + 45
        let tags = fixture.run(count: stop + 3) { hop in
            if hop < quietHops || hop > stop { return .silence }
            return hop == stop ? .wordLikeStopBurst : .echo
        }
        let from = Int64(stop) * fixture.hopSize
        let to = from + fixture.hopSize
        expectMixedCoverage(in: tags, over: from..<to)
        #expect(tags.last?.toSample == to)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func silentReferenceMakesNoClaimEvenWithCaptureEnergy(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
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

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func activeAlignedHopWithoutReplyIDIsNeverTagged(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let warmup = (0..<quietHops).map { fixture.block($0, .silence) }
        // The broadband reference is about -14 dBFS, above the -50 dBFS activity floor.
        let probe = fixture.block(quietHops, .echo)
        let route: SelfEchoClassifier.Route = mode == .frameCanceller
            ? .frameCanceller(raw: probe.raw, readyResidual: nil) : probe.route

        func tags(replyID: String?) -> [SelfEchoTag] {
            let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
            for block in warmup {
                _ = classifier.classify(replyID: nil, reference: block.reference,
                                        route: block.route, alignment: .aligned)
            }
            let tag = classifier.classify(replyID: replyID, reference: probe.reference,
                                          route: route, alignment: .aligned)
            return [tag, classifier.finish()].compactMap { $0 }
        }

        #expect(tags(replyID: nil).isEmpty)
        let control = tags(replyID: "reply")
        let start = probe.reference.startSample
        #expect(control.map(\.replyID) == ["reply"])
        expectMixedCoverage(in: control, over: start..<(start + fixture.hopSize))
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
            if hop < quietHops { return .silence }
            return ((quietHops + 6)..<(quietHops + 11)).contains(hop) ? .nearEnd(-20) : .echo
        }
        let first = fixture.run(count: quietHops + 21, content: contents)
        let second = fixture.run(count: quietHops + 21, content: contents)
        #expect(!first.isEmpty)
        #expect(first == second)
    }
}

struct SelfEchoClassifierForegroundTests {
    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func steadyMinus55DBFSForegroundNeverMakesTalkOverEchoOnly(mode: SelfEchoFixture.Mode) {
        assertTalkOverStaysMixed(mode: mode, foregroundDBFS: -55, replyEchoDBFS: -35)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, Array(-80 ... -55))
    func minus20DBTalkOverStaysMixedAcrossForegroundLevels(mode: SelfEchoFixture.Mode, foregroundDBFS: Int) {
        let level = Double(foregroundDBFS)
        let replyEchoDBFS = mode == .voiceProcessing ? max(-72, level) : -50
        assertTalkOverStaysMixed(mode: mode, foregroundDBFS: level, replyEchoDBFS: replyEchoDBFS)
    }

    private func assertTalkOverStaysMixed(mode: SelfEchoFixture.Mode, foregroundDBFS: Double, replyEchoDBFS: Double) {
        let fixture = SelfEchoFixture(mode: mode)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let replyStart = SelfEchoFixture.quietLeadInHops + 2
        let talkOverStart = replyStart + 10
        let end = talkOverStart + 10
        let cleanEchoDBFS = mode == .voiceProcessing ? foregroundDBFS - 2 : replyEchoDBFS
        var tags = (0..<end).compactMap { hop in
            let hasReply = hop >= replyStart
            let isTalkOver = hop >= talkOverStart
            let content: SelfEchoFixture.Content = hasReply ? (isTalkOver ? .nearEnd(-20) : .echo)
                : .foregroundDBFS(foregroundDBFS)
            let echoLevel = isTalkOver ? replyEchoDBFS : cleanEchoDBFS
            let block = fixture.levelControlledBlock(hop, content, echoDBFS: echoLevel,
                                                     renderGainDB: echoLevel - replyEchoDBFS)
            return classifier.classify(replyID: hasReply ? "reply" : nil, reference: block.reference,
                                       route: block.route, alignment: .aligned)
        }
        if let tail = classifier.finish() { tags.append(tail) }
        let start = Int64(talkOverStart) * fixture.hopSize
        expectMixedCoverage(in: tags, over: start..<(Int64(end) * fixture.hopSize))
    }
}

func expectMixedCoverage(in tags: [SelfEchoTag], over span: Range<Int64>) {
    #expect(tags.allSatisfy { $0.classification == .mixed && $0.confidence == nil })
    #expect(zip(tags, tags.dropFirst()).allSatisfy { $0.toSample <= $1.fromSample })
    let covered = tags.reduce(0) {
        $0 + max(0, min($1.toSample, span.upperBound) - max($1.fromSample, span.lowerBound))
    }
    #expect(covered == span.upperBound - span.lowerBound)
}
