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
