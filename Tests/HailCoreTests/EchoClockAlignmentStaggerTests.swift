@testable import HailCore
import Testing

extension EchoClockAlignmentTests {
    @Test(arguments: [Int64(-24), 24], [false, true])
    func masksStaggeredQueriesBeyondTheHorizon(renderDrift: Int64, captureIsEarlier: Bool) throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        let offset = second / 4
        let captureTime = captureIsEarlier ? second - offset : second + offset
        try clock.observe(.render, sample: 12_000, time: second)
        try clock.observe(.capture, sample: 500, time: captureTime)
        try clock.observe(.render, sample: 60_000 + renderDrift, time: 2 * second)
        try clock.observe(.capture, sample: 48_500, time: captureTime + second)

        let renderEnd = 60_000 + renderDrift
        let quarter = 12_000 + renderDrift / 4
        let mapping = try #require(clock.mapping())

        // The horizon is conservative by design. Elapsed times of 750 ms (earlier) and
        // 500 ms (later) exceed their respective horizons of about 659 ms and 492 ms.
        if captureIsEarlier {
            #expect(mapping.renderSample(atCaptureOffset: 0) == nil)
            #expect(mapping.renderSample(atCaptureOffset: 12_000) == renderEnd)
        } else {
            #expect(mapping.renderSample(atCaptureOffset: 0) == renderEnd + quarter)
            #expect(mapping.renderSample(atCaptureOffset: 12_000) == nil)
        }
    }

    @Test(arguments: [Int64(-24), 24], [false, true])
    func scalesStaggeredAnchorOffsetsByRenderRate(renderDrift: Int64, captureIsEarlier: Bool) throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        let stagger: UInt64 = 100_000_000
        let captureTime = captureIsEarlier ? second - stagger : second + stagger
        try clock.observe(.render, sample: 12_000, time: second)
        try clock.observe(.capture, sample: 500, time: captureTime)
        try clock.observe(.render, sample: 36_000 + renderDrift / 2, time: second + second / 2)
        try clock.observe(.capture, sample: 24_500, time: captureTime + second / 2)

        // The bracketed query is 400 ms from the first render anchor. The extrapolated
        // query is 100 ms from the last anchor. Both are inside the roughly 659 ms horizon.
        let mapping = try #require(clock.mapping())
        if captureIsEarlier {
            #expect(mapping.renderSample(atCaptureOffset: 0) == (renderDrift < 0 ? 31_190 : 31_210))
        } else {
            #expect(mapping.renderSample(atCaptureOffset: 0) == (renderDrift < 0 ? 40_786 : 40_814))
        }
    }
}
