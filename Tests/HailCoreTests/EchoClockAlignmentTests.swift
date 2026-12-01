@testable import HailCore
import Testing

struct EchoClockAlignmentTests {
    private let second: UInt64 = 1_000_000_000

    @Test func mapsAFixedOffsetFromSharedMonotonicTime() throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        try clock.observe(.render, sample: 700, time: second)
        #expect(clock.mapping() == nil)
        try clock.observe(.capture, sample: -20, time: second - 250_000)
        let mapping = try #require(clock.mapping())
        #expect(mapping.renderSample(atCaptureOffset: 0) == 688)
        #expect(mapping.renderSample(atCaptureOffset: 20) == 708)
    }

    @Test(arguments: [Int64(-24), 24])
    func correctsPositiveAndNegativeDrift(renderDrift: Int64) throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        try clock.observe(.render, sample: 12_000, time: second)
        try clock.observe(.capture, sample: 500, time: second)
        try clock.observe(.render, sample: 60_000 + renderDrift, time: 2 * second)
        try clock.observe(.capture, sample: 48_500, time: 2 * second)

        let mapping = try #require(clock.mapping())
        #expect(mapping.renderSample(atCaptureOffset: 0) == 60_000 + renderDrift)
        #expect(mapping.renderSample(atCaptureOffset: 12_000) == 72_000 + 5 * renderDrift / 4)
    }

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

    @Test func maintainsAlignmentWithLargeSampleAndTimeOriginsOverALongRun() throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        let runSeconds = 1_200
        let origin = UInt64.max - UInt64(runSeconds) * second
        let renderStart = Int64.max - 100_000_000
        let captureStart = Int64.min + 100_000_000
        for tick in 0...runSeconds {
            let time = origin + UInt64(tick) * second
            let rendered = renderStart + Int64(tick) * 48_024
            let captured = captureStart + Int64(tick) * 47_976
            try clock.observe(.render, sample: rendered, time: time)
            try clock.observe(.capture, sample: captured, time: time)
            if tick > 0 {
                let mapping = try #require(clock.mapping())
                #expect(mapping.renderSample(atCaptureOffset: 11_994) == rendered + 12_006)
            }
        }
    }

    @Test func dropsBothAnchorsOnClockStepAndRecoversFromAFreshPair() throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        try clock.observe(.render, sample: 0, time: second)
        try clock.observe(.capture, sample: 0, time: second)
        #expect(throws: EchoClockAlignment.Failure.clockStep) {
            try clock.observe(.render, sample: 48_300, time: 2 * second)
        }
        #expect(clock.mapping() == nil)
        try clock.observe(.render, sample: 8, time: 3 * second)
        #expect(clock.mapping() == nil)
        try clock.observe(.capture, sample: 100, time: 3 * second + 250_000)
        let mapping = try #require(clock.mapping())
        #expect(mapping.renderSample(atCaptureOffset: 1) == 21)

        #expect(throws: EchoClockAlignment.Failure.invalidTimestamp) {
            try clock.observe(.capture, sample: 101, time: nil)
        }
        #expect(clock.mapping() == nil)
    }

    @Test func rejectsNonAdvancingTimeAndUnrepresentableSampleDeltas() throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        try clock.observe(.render, sample: 100, time: second)
        #expect(throws: EchoClockAlignment.Failure.clockStep) {
            try clock.observe(.render, sample: 101, time: second)
        }
        try clock.observe(.render, sample: .min, time: second)
        #expect(throws: EchoClockAlignment.Failure.discontinuity) {
            try clock.observe(.render, sample: .max, time: 2 * second)
        }
        try clock.observe(.render, sample: .max, time: second)
        try clock.observe(.capture, sample: 0, time: second)
        let mapping = try #require(clock.mapping())
        #expect(mapping.renderSample(atCaptureOffset: 0) == .max)
        #expect(mapping.renderSample(atCaptureOffset: 1) == nil)
    }

    @Test(arguments: [UInt64(988_582_332), 988_582_333], [false, true])
    func enforcesTheMeasuredRateHorizonAtNanosecondBoundary(elapsed: UInt64, bracketed: Bool) throws {
        var clock = EchoClockAlignment(sampleRate: 48_000)
        try clock.observe(.render, sample: 0, time: second)
        try clock.observe(.render, sample: 48_000, time: 2 * second)
        if bracketed { try clock.observe(.render, sample: 192_000, time: 5 * second) }
        try clock.observe(.capture, sample: 0, time: 2 * second + elapsed)

        // At 48 kHz with a nominal estimate, the drift, timestamp and rounding budget expires at 988,582,332.33 ns.
        let mapping = try #require(clock.mapping())
        let expected: Int64? = elapsed == 988_582_332 ? 95_452 : nil
        #expect(mapping.renderSample(atCaptureOffset: 0) == expected)
    }
}

struct EchoClockCaptureAlignmentTests {
    private let second: UInt64 = 1_000_000_000

    @Test func masksWarmupWhenRateUncertaintyCanChangeAnyRenderGroup() throws {
        let format = EchoPCMFormat(sampleRate: 48_000, channels: 1)
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 48_049, captureCapacity: 2_000)
        let generation = alignment.generation
        var played = Array(repeating: Int16(17), count: 48_048)
        played[2_004] = 34
        try alignment.recordPlayed(EchoPCMFrame(format: format, startSample: 0, samples: played),
                                   at: second, generation: generation)

        let first = EchoPCMFrame(format: format, startSample: 0, samples: Array(repeating: 91, count: 2_000))
        let firstOutput = try alignment.alignCapture(first, at: second, generation: generation)
        expectMasked(firstOutput, matching: first, reason: .timingUnavailable)
        let next = EchoPCMFrame(format: format, startSample: 2_000, samples: [92, 93])
        let nextOutput = try alignment.alignCapture(next, at: second + 41_666_667, generation: generation)
        expectMasked(nextOutput, matching: next, reason: .timingUnavailable)

        try alignment.recordPlayoutSilence(startSample: 48_048, sampleCount: 1, at: 2 * second, generation: generation)
        let resumed = EchoPCMFrame(format: format, startSample: 2_002, samples: [94])
        let output = try alignment.alignCapture(resumed, at: second + 41_708_333, generation: generation)
        guard case .aligned(let reference, let capture) = output else {
            Issue.record("Expected alignment after measuring the render rate")
            return
        }
        #expect(reference == EchoPCMFrame(format: format, startSample: 2_002, samples: [34]))
        #expect(capture == resumed)
    }

    @Test func alignsDelayedCaptureUsingTheRenderAnchorsAroundItsTime() throws {
        let format = EchoPCMFormat(sampleRate: 48_000, channels: 1)
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 80_000, captureCapacity: 2)
        let generation = alignment.generation
        var played = Array(repeating: Int16(17), count: 48_000)
        played[24_000] = 31
        played[24_001] = 32
        try alignment.recordPlayed(EchoPCMFrame(format: format, startSample: 0, samples: played),
                                   at: 0, generation: generation)
        try alignment.recordPlayoutSilence(startSample: 48_000, sampleCount: 48_048, at: second, generation: generation)
        try alignment.recordPlayoutSilence(startSample: 96_048, sampleCount: 1, at: 2 * second, generation: generation)

        let input = EchoPCMFrame(format: format, startSample: 0, samples: [91, 92])
        let output = try alignment.alignCapture(input, at: second / 2, generation: generation)
        guard case .aligned(let reference, let capture) = output else {
            Issue.record("Expected alignment with retained bracketing timestamps")
            return
        }
        #expect(reference == EchoPCMFrame(format: format, startSample: 0, samples: [31, 32]))
        #expect(capture == input)
    }

    @Test func invalidatesAlignmentOnAOneSampleClockStep() throws {
        let format = EchoPCMFormat(sampleRate: 16_000, channels: 1)
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 321, captureCapacity: 2)
        let generation = alignment.generation
        try alignment.recordPlayoutSilence(startSample: -160, sampleCount: 160, at: second - 10_000_000,
                                           generation: generation)
        try alignment.recordPlayoutSilence(startSample: 0, sampleCount: 160, at: second, generation: generation)
        let start = second + 10_000_000
        let samplePeriod: UInt64 = 62_500
        #expect(throws: EchoCaptureAlignment.Failure.clock(.clockStep)) {
            try alignment.recordPlayoutSilence(startSample: 160, sampleCount: 2, at: start + samplePeriod,
                                               generation: generation)
        }
        let input = EchoPCMFrame(format: format, startSample: 160, samples: [91])
        let masked = try alignment.alignCapture(input, at: start, generation: generation)
        expectMasked(masked, matching: input, reason: .timingUnavailable)

        let played = EchoPCMFrame(format: format, startSample: 160, samples: [31, 32])
        try alignment.recordPlayed(played, at: start, generation: generation)
        let resumed = EchoPCMFrame(format: format, startSample: 161, samples: [92])
        let output = try alignment.alignCapture(resumed, at: start + samplePeriod, generation: generation)
        guard case .aligned(let reference, let capture) = output else {
            Issue.record("Expected alignment after re-establishing timing")
            return
        }
        #expect(reference == EchoPCMFrame(format: format, startSample: 161, samples: [32]))
        #expect(capture == resumed)
    }
}
