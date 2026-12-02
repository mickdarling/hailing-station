import HailCore
import Testing

struct SelfEchoClassifierTimelineTests {
    private let fixture = SelfEchoFixture(mode: .frameCanceller)

    @Test func disabledByDefault() {
        let classifier = SelfEchoClassifier()
        #expect(feed(classifier, hops: 0..<13).isEmpty)
        #expect(classifier.finish() == nil)
    }

    @Test func resetsRestartWarmupOnCaptureClock() {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        #expect(!feed(classifier, hops: 0..<11).isEmpty)
        classifier.reset()

        #expect(feed(classifier, hops: 11..<16).isEmpty)
        let tags = feed(classifier, hops: 16..<21)
        #expect(tags.first?.fromSample == 16 * fixture.hopSize)
        #expect(tags.first?.toSample == 21 * fixture.hopSize)
    }

    @Test func disableClearsPendingSpanAndRestartsWarmup() {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        #expect(!feed(classifier, hops: 0..<11).isEmpty)
        classifier.setEnabled(false)
        #expect(feed(classifier, hops: 11..<14).isEmpty)
        classifier.setEnabled(true)

        #expect(feed(classifier, hops: 14..<19).isEmpty)
        let tags = feed(classifier, hops: 19..<24)
        #expect(tags.first?.fromSample == 19 * fixture.hopSize)
        #expect(tags.first?.toSample == 24 * fixture.hopSize)
    }

    @Test func modeAndFormatChangeRestartsWarmup() {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        #expect(!feed(classifier, hops: 0..<10).isEmpty)
        let changed = SelfEchoFixture(mode: .voiceProcessing)
        var tags: [SelfEchoTag] = []
        for hop in 30..<40 {
            let block = changed.block(hop, hop < 32 ? .silence : .echo)
            let tag = classifier.classify(replyID: "route", reference: block.reference,
                                          route: block.route, alignment: .aligned)
            if hop < 35 { #expect(tag == nil) }
            if let tag { tags.append(tag) }
        }
        #expect(tags.first?.fromSample == 35 * changed.hopSize)
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases, [SelfEchoClassifier.Alignment.masked, .uncertain])
    func firstAlignedActiveHopAfterMaskedOrUncertainStretchIsMixed(
        mode: SelfEchoFixture.Mode, alignment: SelfEchoClassifier.Alignment
    ) {
        let fixture = SelfEchoFixture(mode: mode)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let gap = 8..<11
        var tags = (0..<17).compactMap { hop in
            let block = fixture.block(hop, hop < 2 ? .silence : .echo)
            return classifier.classify(replyID: "reply", reference: block.reference, route: block.route,
                                       alignment: gap.contains(hop) ? alignment : .aligned)
        }
        if let tail = classifier.finish() { tags.append(tail) }
        let start = Int64(gap.lowerBound) * fixture.hopSize
        let end = Int64(gap.upperBound) * fixture.hopSize
        #expect(tags.contains { $0.toSample == start })
        #expect(tags.allSatisfy { $0.toSample <= start || $0.fromSample >= end })
        expectMixedCoverage(in: tags, over: end..<(end + fixture.hopSize))
    }

    @Test func mergesAdjacentSameClassInSpansUpToFiveHops() {
        let leadIn = SelfEchoFixture.quietLeadInHops
        let tags = fixture.run(
            count: leadIn + 18, replyID: { $0 < leadIn + 5 ? "calibration" : "reply" },
            content: { $0 < leadIn ? .silence : .echo }
        ).filter { $0.replyID == "reply" }
        #expect(tags.map(\.fromSample) == [5, 10, 15].map { Int64(leadIn + $0) * fixture.hopSize })
        #expect(tags.map(\.toSample) == [10, 15, 18].map { Int64(leadIn + $0) * fixture.hopSize })
        #expect(tags.allSatisfy { $0.classification == .mixed && $0.confidence == nil })
    }

    @Test func neverExceedsTenTagsPerCaptureClockSecondWhenSpansCannotMerge() {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        var tags = feed(classifier, hops: 0..<35, distinctReplies: true)
        if let tail = classifier.finish() { tags.append(tail) }
        #expect(tags.count == 30)
        #expect(tags.allSatisfy { $0.toSample - $0.fromSample == fixture.hopSize })
        let second = fixture.hopSize * 10
        for index in 10..<tags.count {
            #expect(tags[index].fromSample - tags[index - 10].fromSample >= second)
        }
    }

    @Test func fractionalSourceHopsUseCapturePositionsAndRespectTheSpanLimit() {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let rate = 11_025
        let format = EchoPCMFormat(sampleRate: rate, channels: 1)
        let tags = (0..<18).compactMap { hop in
            let from = hop * rate / 10
            let to = (hop + 1) * rate / 10
            let block = EchoPCMFrame(format: format, startSample: Int64(from),
                                     samples: Array(repeating: 1_000, count: to - from))
            return classifier.classify(replyID: "reply", reference: block,
                                       route: .frameCanceller(raw: block, readyResidual: nil), alignment: .aligned)
        }
        #expect(tags.first?.fromSample == Int64((rate + 1) / 2))
        #expect(tags.allSatisfy { $0.toSample - $0.fromSample <= rate / 2 })
        #expect(classifier.finish()?.toSample == Int64(18 * rate / 10))
    }

    @Test func fractionalHopsNeverExceedTenTagsPerCaptureClockSecond() {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let rate = 11_025
        let format = EchoPCMFormat(sampleRate: rate, channels: 1)
        var tags = (0..<35).compactMap { hop in
            let from = hop * rate / 10
            let to = (hop + 1) * rate / 10
            let block = EchoPCMFrame(format: format, startSample: Int64(from),
                                     samples: Array(repeating: 1_000, count: to - from))
            return classifier.classify(replyID: "reply_\(hop)", reference: block,
                                       route: .frameCanceller(raw: block, readyResidual: nil), alignment: .aligned)
        }
        if let tail = classifier.finish() { tags.append(tail) }
        #expect(tags.count == 30)
        #expect(tags.first?.fromSample == 5_513)
        #expect(tags.dropFirst(10).first?.fromSample == 16_538)
        for (earlier, later) in zip(tags, tags.dropFirst(10)) {
            #expect(later.fromSample - earlier.fromSample >= Int64(rate))
        }
    }

    @Test(arguments: SelfEchoFixture.Mode.allCases)
    func classificationLeavesAllPCMInputsIdentical(mode: SelfEchoFixture.Mode) {
        let fixture = SelfEchoFixture(mode: mode)
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let leadIn = SelfEchoFixture.quietLeadInHops
        var sawMixed = false
        for hop in 0..<(leadIn + 11) {
            let content: SelfEchoFixture.Content = hop < leadIn ? .silence : .echo
            let block = fixture.block(hop, content)
            let expected = fixture.block(hop, content)
            let tag = classifier.classify(replyID: "reply", reference: block.reference,
                                          route: block.route, alignment: .aligned)
            if tag?.classification == .mixed { sawMixed = true }
            #expect(block.reference == expected.reference)
            #expect(block.raw == expected.raw)
            #expect(block.cleaned == expected.cleaned)
        }
        #expect(sawMixed)
    }

    private func feed(
        _ classifier: SelfEchoClassifier, hops: Range<Int>, distinctReplies: Bool = false
    ) -> [SelfEchoTag] {
        hops.compactMap { hop in
            let block = fixture.block(hop, hop < 2 ? .silence : .echo)
            return classifier.classify(replyID: distinctReplies ? "reply_\(hop)" : "repeat",
                                       reference: block.reference, route: block.route, alignment: .aligned)
        }
    }
}

struct SelfEchoTagTests {
    @Test(arguments: ["", "white space", "slash/value", "é", String(repeating: "a", count: 65)])
    func rejectsInvalidReplyID(_ id: String) {
        #expect(SelfEchoTag(replyID: id, fromSample: 0, toSample: 1, classification: .echoOnly,
                            confidence: nil) == nil)
    }

    @Test(arguments: [(Int64(-1), Int64(1)), (4, 4), (4, 3), (0, -1)])
    func rejectsInvalidCaptureSpan(from: Int64, to: Int64) {
        #expect(SelfEchoTag(replyID: "reply", fromSample: from, toSample: to, classification: .mixed,
                            confidence: nil) == nil)
    }

    @Test func acceptsBoundedASCIITokenAndQuantizesConfidence() throws {
        let reply = String(repeating: "aZ0_", count: 15) + "z9_-"
        let tag = try #require(SelfEchoTag(replyID: reply, fromSample: 0, toSample: 1, classification: .echoOnly,
                                            confidence: 0.626))
        #expect(tag.replyID == reply)
        #expect(tag.classification.rawValue == "echo_only")
        #expect(tag.confidence == 0.65)
    }

    @Test(arguments: [-0.1, 1.1, Double.nan, .infinity])
    func rejectsInvalidConfidence(_ confidence: Double) {
        #expect(SelfEchoTag(replyID: "reply", fromSample: 0, toSample: 1, classification: .mixed,
                            confidence: confidence) == nil)
    }
}
