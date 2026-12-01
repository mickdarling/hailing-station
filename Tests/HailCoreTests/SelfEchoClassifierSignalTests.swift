import HailCore
import Testing

struct SelfEchoClassifierSignalTests {
    private let quietHops = SelfEchoFixture.quietLeadInHops

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func echoOnlyAfterWarmup(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let replyHops = 45
        let tags = fixture.run(count: quietHops + replyHops) { $0 < quietHops ? .silence : .echo }
        let eligible = Int64(replyHops) * fixture.hopSize
        let allTagged = tags.reduce(Int64(0)) { $0 + $1.toSample - $1.fromSample }
        let echoOnly = tags.filter { $0.classification == .echoOnly }
            .reduce(Int64(0)) { $0 + $1.toSample - $1.fromSample }
        #expect(tags.first?.fromSample == Int64(quietHops) * fixture.hopSize)
        #expect(allTagged == eligible)
        let fraction = Double(echoOnly) / Double(eligible)
        print("SelfEcho echo_only fraction (\(mode)): \(echoOnly)/\(eligible) = \(fraction)")
        #expect(fraction >= 0.95)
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
        let firstBurst = Int64(quietHops + 6) * fixture.hopSize
        #expect(tags.contains { $0.classification == .echoOnly && $0.toSample <= firstBurst })
        for hop in bursts.flatMap({ $0 }) {
            let start = Int64(hop) * fixture.hopSize
            let end = start + fixture.hopSize
            let covering = tags.filter { $0.fromSample < end && $0.toSample > start }
            #expect(covering.count == 1)
            #expect(covering.allSatisfy { $0.classification == .mixed })
        }
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, [2, 12])
    func foregroundBeforeReplyNeverMakesTalkOverEchoOnly(mode: SelfEchoFixture.Mode, foregroundHops: Int) {
        // Clean reply echo gives a contaminated floor a chance to admit -20 dB double-talk.
        let fixture = SelfEchoFixture(mode: mode, vpioReplyNoisePowerRatio: 0, vpioGain: 1.0 / 64)
        let talkOverStart = foregroundHops + 5
        let end = talkOverStart + 12
        let tags = fixture.run(count: end) { hop in
            if hop < foregroundHops { return .foreground(5) }
            return hop < talkOverStart ? .echo : .nearEnd(-20)
        }
        #expect(!tags.contains { $0.classification == .echoOnly })
        let talkOverSample = Int64(talkOverStart) * fixture.hopSize
        let covered = tags.reduce(Int64(0)) { $0 + max(0, $1.toSample - max(talkOverSample, $1.fromSample)) }
        #expect(covered == Int64(end - talkOverStart) * fixture.hopSize)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func echoedSyntheticWordLikeStopBurstIsEchoOnly(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode, vpioReplyNoisePowerRatio: 0)
        // Let the broadband transfer estimate settle before changing the waveform.
        let stop = quietHops + 45
        let tags = fixture.run(count: stop + 3) { hop in
            if hop < quietHops || hop > stop { return .silence }
            return hop == stop ? .wordLikeStopBurst : .echo
        }
        let from = Int64(stop) * fixture.hopSize
        let to = from + fixture.hopSize
        #expect(tags.contains { $0.classification == .echoOnly && $0.toSample <= from })
        #expect(tags.contains { $0.classification == .echoOnly && $0.fromSample <= from && $0.toSample == to })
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
            if hop < quietHops { return .silence }
            return ((quietHops + 6)..<(quietHops + 11)).contains(hop) ? .nearEnd(-20) : .echo
        }
        let first = fixture.run(count: quietHops + 21, content: contents)
        let second = fixture.run(count: quietHops + 21, content: contents)
        #expect(!first.isEmpty)
        #expect(first == second)
    }

    @Test func zeroCaptureBandPowerMakesCoherenceUnavailableAfterLearning() {
        let fixture = SelfEchoFixture(mode: .frameCanceller)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let end = quietHops + 15
        var tags = (0..<end).compactMap { hop in
            let block = fixture.block(hop, hop < quietHops ? .silence : .echo)
            let silent = EchoPCMFrame(format: block.raw.format, startSample: block.raw.startSample,
                                      samples: Array(repeating: 0, count: block.raw.samples.count))
            return classifier.classify(replyID: "reply", reference: block.reference,
                                       route: .frameCanceller(raw: hop < quietHops + 8 ? block.raw : silent,
                                                              readyResidual: block.cleaned), alignment: .aligned)
        }
        if let tail = classifier.finish() { tags.append(tail) }
        #expect(tags.contains { $0.classification == .echoOnly })
        #expect(tags.last?.classification == .mixed)
        #expect(tags.last?.confidence == nil)
        #expect(tags.last?.toSample == Int64(end) * fixture.hopSize)
    }
}

struct SelfEchoClassifierFloorTests {
    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func steadyMinus55DBFSForegroundNeverMakesTalkOverEchoOnly(mode: SelfEchoFixture.Mode) {
        assertTalkOverStaysMixed(mode: mode, floorDBFS: -55, replyEchoDBFS: -35)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, Array(-80 ... -55))
    func minus20DBTalkOverStaysMixedAcrossNoiseFloors(mode: SelfEchoFixture.Mode, floorDBFS: Int) {
        let floor = Double(floorDBFS)
        // Keep cleaned echo near the floor when Int16 resolution permits it.
        let replyEchoDBFS = mode == .voiceProcessing ? max(-72, floor) : -50
        assertTalkOverStaysMixed(mode: mode, floorDBFS: floor, replyEchoDBFS: replyEchoDBFS)
    }

    private func assertTalkOverStaysMixed(mode: SelfEchoFixture.Mode, floorDBFS: Double, replyEchoDBFS: Double) {
        let fixture = SelfEchoFixture(mode: mode)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let replyStart = SelfEchoFixture.quietLeadInHops + 2
        let talkOverStart = replyStart + 10
        let end = talkOverStart + 10
        let bootstrapEchoDBFS = mode == .voiceProcessing ? floorDBFS - 2 : replyEchoDBFS
        var tags = (0..<end).compactMap { hop in
            let hasReply = hop >= replyStart
            let isTalkOver = hop >= talkOverStart
            let content: SelfEchoFixture.Content = hasReply ? (isTalkOver ? .nearEnd(-20) : .echo)
                : .foregroundDBFS(floorDBFS)
            // Start below the tracked floor so clean VPIO echo can bootstrap H. Raise render
            // and echo together at talk-over to preserve the same transfer path.
            let echoLevel = isTalkOver ? replyEchoDBFS : bootstrapEchoDBFS
            let block = fixture.levelControlledBlock(hop, content, echoDBFS: echoLevel,
                                                     renderGainDB: echoLevel - replyEchoDBFS)
            return classifier.classify(replyID: hasReply ? "reply" : nil, reference: block.reference,
                                       route: block.route, alignment: .aligned)
        }
        if let tail = classifier.finish() { tags.append(tail) }
        let start = Int64(talkOverStart) * fixture.hopSize
        #expect(tags.contains { $0.toSample <= start && $0.confidence != nil })
        let overlap = tags.filter { $0.toSample > start }
        #expect(overlap.allSatisfy { $0.classification == .mixed })
        let covered = overlap.reduce(Int64(0)) { $0 + $1.toSample - max(start, $1.fromSample) }
        #expect(covered == Int64(end - talkOverStart) * fixture.hopSize)
        if floorDBFS > -60 {
            #expect(tags.allSatisfy { $0.classification == .mixed })
        }
    }
}
