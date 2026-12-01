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
}
