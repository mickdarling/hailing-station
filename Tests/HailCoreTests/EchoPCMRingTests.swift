@testable import HailCore
import Testing

struct EchoPCMRingTests {
    private let mono = EchoPCMFormat(sampleRate: 16_000, channels: 1)
    private let stereo = EchoPCMFormat(sampleRate: 48_000, channels: 2)

    @Test func wrapsWithoutSplittingStereoGroups() throws {
        var ring = try EchoPCMRing(format: stereo, capacity: 4)
        let initial = EchoPCMFrame(format: stereo, startSample: -1, samples: [1, -1, 2, -2, 3, -3])
        let next = EchoPCMFrame(format: stereo, startSample: 2, samples: [4, -4, 5, -5, 6, -6])
        let firstEviction = try ring.append(initial)
        let nextEviction = try ring.append(next)
        #expect(firstEviction == 0)
        #expect(nextEviction == 2)
        #expect(ring.retained == 1..<5)
        let retained = try ring.read(1..<5)
        #expect(retained.startSample == 1)
        #expect(retained.endSample == 5)
        #expect(retained.samples == [3, -3, 4, -4, 5, -5, 6, -6])
        #expect(throws: EchoPCMRing.Failure.missingHistory) { try ring.read(0..<2) }
        #expect(throws: EchoPCMRing.Failure.missingHistory) { try ring.read(4..<6) }
    }

    @Test func keepsOnlyTheNewestSamplesAtCapacity() throws {
        var ring = try EchoPCMRing(format: mono, capacity: 3)
        let full = EchoPCMFrame(format: mono, startSample: 7, samples: [1, 2, 3])
        let oversized = EchoPCMFrame(format: mono, startSample: 10, samples: [4, 5, 6, 7, 8])
        let firstEviction = try ring.append(full)
        let nextEviction = try ring.append(oversized)
        #expect(firstEviction == 0)
        #expect(nextEviction == 5)
        #expect(try ring.read(12..<15).samples == [6, 7, 8])

        ring.reset()
        #expect(ring.retained == nil)
        #expect(throws: EchoPCMRing.Failure.missingHistory) { try ring.read(12..<15) }
        try ring.appendSilence(startSample: 12, sampleCount: 3)
        #expect(try ring.read(12..<15).samples == [0, 0, 0])
    }

    @Test func rejectsMalformedAndDiscontinuousSpansWithoutChangingHistory() throws {
        var ring = try EchoPCMRing(format: stereo, capacity: 3)
        let valid = EchoPCMFrame(format: stereo, startSample: 4, samples: [1, -1])
        try ring.append(valid)
        let malformed = [
            EchoPCMFrame(format: stereo, startSample: 5, samples: []),
            EchoPCMFrame(format: stereo, startSample: 5, samples: [2, -2, 3]),
            EchoPCMFrame(format: mono, startSample: 5, samples: [3, 4])
        ]
        for frame in malformed {
            #expect(throws: EchoPCMRing.Failure.invalidSpan) { try ring.append(frame) }
        }
        for start in [Int64(4), 6] {
            let frame = EchoPCMFrame(format: stereo, startSample: start, samples: [2, -2])
            #expect(throws: EchoPCMRing.Failure.discontinuity) { try ring.append(frame) }
        }
        #expect(throws: EchoPCMRing.Failure.invalidSpan) { try ring.appendSilence(startSample: 5, sampleCount: -1) }
        #expect(throws: EchoPCMRing.Failure.invalidSpan) { try ring.read(5..<5) }
        #expect(try ring.read(4..<5) == valid)
    }

    @Test func checksAllocationAndSpanArithmeticAtIntegerLimits() throws {
        for capacity in [0, -1, Int.max] {
            #expect(throws: EchoPCMRing.Failure.invalidCapacity) {
                try EchoPCMRing(format: stereo, capacity: capacity)
            }
        }

        var ring = try EchoPCMRing(format: mono, capacity: 4)
        try ring.appendSilence(startSample: -3, sampleCount: 3)
        let evicted = try ring.appendSilence(startSample: 0, sampleCount: .max)
        #expect(evicted == Int.max - 1)
        #expect(try ring.read((Int64.max - 4)..<Int64.max).samples == [0, 0, 0, 0])
        let overflowing = EchoPCMFrame(format: mono, startSample: .max, samples: [1])
        #expect(throws: EchoPCMRing.Failure.invalidSpan) { try ring.append(overflowing) }
        #expect(throws: EchoPCMRing.Failure.invalidSpan) { try ring.appendSilence(startSample: .max, sampleCount: 1) }
        #expect(throws: EchoPCMRing.Failure.missingHistory) { try ring.read(Int64.min..<Int64.max) }

        ring.reset()
        let lowest = EchoPCMFrame(format: mono, startSample: .min, samples: [1, 2])
        try ring.append(lowest)
        #expect(try ring.read(Int64.min..<(Int64.min + 2)) == lowest)
    }
}

struct EchoRetainedPlayoutAlignmentTests {
    private let format = EchoPCMFormat(sampleRate: 48_000, channels: 1)
    private let second: UInt64 = 1_000_000_000

    @Test func masksTwoSecondsAfterRenderRateChanges() throws {
        let trueOffset = 2 * 48_036
        let alignment = try EchoCaptureAlignment(
            format: format, renderCapacity: 48_000 + trueOffset + 2, captureCapacity: 2
        )
        let generation = alignment.generation
        try alignment.recordPlayoutSilence(startSample: 0, sampleCount: 48_000, at: second, generation: generation)
        var played = Array(repeating: Int16(31), count: trueOffset + 2)
        played[trueOffset] = 32
        try alignment.recordPlayed(EchoPCMFrame(format: format, startSample: 48_000, samples: played),
                                   at: 2 * second, generation: generation)

        let input = EchoPCMFrame(format: format, startSample: 0, samples: [91, 92])
        let output = try alignment.alignCapture(input, at: 4 * second, generation: generation)
        expectMasked(output, matching: input, reason: .timingUnavailable)
    }

    @Test(arguments: [10, 20])
    func maintainsAlignmentAtTenAndTwentyMillisecondAnchorCadence(milliseconds: Int) throws {
        let count = format.sampleRate * milliseconds / 1_000
        let interval = UInt64(milliseconds) * 1_000_000
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 2 * count, captureCapacity: count)
        let generation = alignment.generation
        try alignment.recordPlayoutSilence(startSample: -Int64(count), sampleCount: count,
                                           at: second - interval, generation: generation)

        for block in 0..<(4_000 / milliseconds) {
            let start = Int64(block * count)
            let time = second + UInt64(block) * interval
            let base = block.isMultiple(of: 2) ? 2 * count : 0
            let ramp = (base..<(base + count)).map(Int16.init)
            let played = EchoPCMFrame(format: format, startSample: start, samples: ramp)
            try alignment.recordPlayed(played, at: time, generation: generation)
            let input = EchoPCMFrame(format: format, startSample: start, samples: Array(repeating: -1, count: count))
            let output = try alignment.alignCapture(input, at: time, generation: generation)
            guard case .aligned(let reference, let capture) = output else {
                Issue.record("Expected continuous alignment at block \(block)")
                return
            }
            #expect(capture == input)
            #expect(reference.startSample == input.startSample)
            #expect(reference.endSample == input.endSample)
            #expect(reference.samples.enumerated().allSatisfy { offset, sample in
                // Within each callback playout drifts at +750 ppm, then -750 ppm back to the next anchor.
                let truePosition = Double(offset) + Double(min(offset, count - offset)) * 0.00075
                return abs(Double(Int(sample) - base) - truePosition) <= 48
            })
        }
    }

    @Test func masksTheUncertainMiddleBetweenRenderAnchors() throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 144_001, captureCapacity: 2)
        let generation = alignment.generation
        try alignment.recordPlayoutSilence(startSample: 0, sampleCount: 144_000, at: second, generation: generation)
        try alignment.recordPlayoutSilence(startSample: 144_000, sampleCount: 1, at: 4 * second, generation: generation)

        let input = EchoPCMFrame(format: format, startSample: 0, samples: [91, 92])
        let output = try alignment.alignCapture(input, at: 2 * second + second / 2, generation: generation)
        expectMasked(output, matching: input, reason: .timingUnavailable)
    }

    @Test func boundsErrorAfterAnInRangeOneSampleStep() throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 96_002, captureCapacity: 1)
        let generation = alignment.generation
        try alignment.recordPlayoutSilence(startSample: 0, sampleCount: 48_000, at: second, generation: generation)
        let ramp = (-24_001...23_999).map(Int16.init)
        try alignment.recordPlayed(EchoPCMFrame(format: format, startSample: 48_000, samples: ramp),
                                   at: 2 * second, generation: generation)
        try alignment.recordPlayoutSilence(startSample: 96_001, sampleCount: 1, at: 3 * second, generation: generation)

        let input = EchoPCMFrame(format: format, startSample: 0, samples: [91])
        let output = try alignment.alignCapture(input, at: 2 * second + second / 2, generation: generation)
        guard case .aligned(let reference, _) = output else {
            Issue.record("Expected alignment within tolerance of the one-sample step")
            return
        }
        // Ramp zero marks the true playout position, 72,001, after the one-sample step.
        let error = try #require(reference.samples.first)
        #expect(abs(Int(error)) <= 48)
    }

    @Test(arguments: [-0.5, 0.5])
    func boundsErrorAtAHalfSampleWithQuantizedTimestamps(quantization: Double) throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 4, captureCapacity: 1)
        let generation = alignment.generation
        let played = EchoPCMFrame(format: format, startSample: 0, samples: [0, 1, 2])
        try alignment.recordPlayed(played, at: second, generation: generation)
        try alignment.recordPlayoutSilence(startSample: 3, sampleCount: 1, at: second + 62_500, generation: generation)
        let input = EchoPCMFrame(format: format, startSample: 0, samples: [91])
        let output = try alignment.alignCapture(input, at: second + 31_250, generation: generation)
        guard case .aligned(let reference, _) = output else {
            Issue.record("Expected alignment within tolerance at a quantized half sample")
            return
        }
        let actual = try #require(reference.samples.first)
        let truePosition = 1.5 + quantization * 48_000 / Double(second)
        #expect(abs(Double(actual) - truePosition) <= 0.501)
    }
}
