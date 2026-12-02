import HailCore
import Testing

struct SelfEchoClassifierCadenceTests {
    @Test func fractionalSourceHopsUseCapturePositionsAndRespectTheSpanLimit() {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        let rate = 11_025
        let tags = feed(classifier, rate: rate, count: 18)
        #expect(tags.first?.fromSample == Int64((rate + 1) / 2))
        #expect(tags.allSatisfy { $0.toSample - $0.fromSample <= rate / 2 })
        #expect(classifier.finish()?.toSample == Int64(18 * rate / 10))
    }

    @Test func fractionalHopsNeverExceedTenTagsPerCaptureClockSecond() {
        let rate = 11_025
        let tags = run(rate: rate, count: 35, distinctReplies: true)
        #expect(tags.count == 30)
        #expect(tags.first?.fromSample == 5_513)
        // The original floor-grid interval spans two hops on the new cadence.
        expectMixedCoverage(in: tags, over: 16_537..<17_640)
        for (earlier, later) in zip(tags, tags.dropFirst(10)) {
            #expect(later.fromSample - earlier.fromSample >= Int64(rate))
        }
    }

    @Test(arguments: [8_000, 11_025, 13, 16_000, 22_050, 44_100, 48_000], [true, false])
    func activeHopsHaveCompleteMixedCoverageWithinRateAndSpanLimits(rate: Int, distinctReplies: Bool) {
        let count = 43
        let tags = run(rate: rate, count: count, distinctReplies: distinctReplies)
        let warmupEnd = Int64((rate + 1) / 2)
        let end = boundary(count, rate: rate)
        #expect(tags.first?.fromSample == warmupEnd)
        #expect(tags.last?.toSample == end)
        expectMixedCoverage(in: tags, over: warmupEnd..<end)
        for (earlier, later) in zip(tags, tags.dropFirst()) {
            #expect(earlier.toSample == later.fromSample)
            if !distinctReplies {
                #expect(later.toSample - earlier.fromSample > Int64(rate / 2))
            }
        }
        #expect(tags.allSatisfy { $0.fromSample < $0.toSample && $0.toSample - $0.fromSample <= Int64(rate / 2) })
        for (earlier, later) in zip(tags, tags.dropFirst(10)) {
            #expect(later.fromSample - earlier.fromSample >= Int64(rate))
        }
        if distinctReplies {
            let eligibleHops = (0..<count).filter { boundary($0 + 1, rate: rate) > warmupEnd }
            #expect(tags.count == eligibleHops.count)
            for (tag, hop) in zip(tags, eligibleHops) {
                #expect(tag.replyID == "reply_\(hop)")
                #expect(tag.fromSample == max(warmupEnd, boundary(hop, rate: rate)))
                #expect(tag.toSample == boundary(hop + 1, rate: rate))
            }
        } else {
            #expect(tags.allSatisfy { $0.replyID == "reply" })
        }
    }

    @Test func exact11025HzReviewHopIsTaggedWithoutClipping() throws {
        // Place a full hop at the review's exact coordinates on the rounded-up cadence.
        let tags = run(rate: 11_025, count: 35, distinctReplies: true, origin: 1_102)
        let hop = try #require(tags.first { $0.replyID == "reply_14" })
        #expect(hop.fromSample == 16_537)
        #expect(hop.toSample == 17_640)
        #expect(hop.classification == .mixed)
    }

    @Test func sixth13HzHopEndsAtWarmupAndMakesNoClaim() throws {
        let rate = 13
        #expect(boundary(5, rate: rate) == 6)
        #expect(boundary(6, rate: rate) == 7)
        let tags = run(rate: rate, count: 17, distinctReplies: true)
        #expect(!tags.contains { $0.replyID == "reply_5" })
        let first = try #require(tags.first)
        #expect(first.replyID == "reply_6")
        #expect(first.fromSample == 7)
        #expect(first.toSample == 10)
        #expect(first.classification == .mixed)
    }

    private func boundary(_ hop: Int, rate: Int) -> Int64 {
        let previousFloorBoundary = (hop - 1) * rate / 10
        let roundUp = previousFloorBoundary >= (rate + 1) / 2
        return Int64((hop * rate + (roundUp ? 9 : 0)) / 10)
    }

    private func feed(
        _ classifier: SelfEchoClassifier, rate: Int, count: Int, distinctReplies: Bool = false, origin: Int64 = 0
    ) -> [SelfEchoTag] {
        let format = EchoPCMFormat(sampleRate: rate, channels: 1)
        return (0..<count).compactMap { hop in
            let from = boundary(hop, rate: rate)
            let to = boundary(hop + 1, rate: rate)
            let block = EchoPCMFrame(format: format, startSample: origin + from,
                                     samples: Array(repeating: 1_000, count: Int(to - from)))
            return classifier.classify(replyID: distinctReplies ? "reply_\(hop)" : "reply", reference: block,
                                       route: .frameCanceller(raw: block, readyResidual: nil), alignment: .aligned)
        }
    }

    private func run(rate: Int, count: Int, distinctReplies: Bool, origin: Int64 = 0) -> [SelfEchoTag] {
        let classifier = SelfEchoClassifier(configuration: .init(enabled: true))
        var tags = feed(classifier, rate: rate, count: count, distinctReplies: distinctReplies, origin: origin)
        if let tail = classifier.finish() { tags.append(tail) }
        return tags
    }
}
