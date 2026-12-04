@testable import HailAEC3Canceller
import HailCore
import Synchronization
import Testing

struct AEC3RenderHistoryTests {
    private let format = EchoPCMFormat(sampleRate: 16_000, channels: 1)
    private let block = 160

    @Test func renderHistoryPrunesExpiredSpansBehindALongOverlap() throws {
        var calls = AEC3NativeCalls()
        let lastRender = Mutex<[Int16]>([])
        calls.render = { _, pointer, count in
            lastRender.withLock { $0 = Array(UnsafeBufferPointer(start: pointer, count: count)) }
            return 0
        }
        calls.capture = { _, _, _ in 0 }
        calls.delay = { _ in 80 }
        let canceller = AEC3EchoCanceller(calls: calls, executor: aec3Inline, nativeLag: 0)
        try canceller.configure(format: format)
        let overlapBlocks = 56
        try canceller.render(reference: frame(at: 0, groups: overlapBlocks * block, sample: 11))

        for index in 0..<1_024 {
            let start = index * block
            // More than 512 short spans expire before the first, long span expires.
            for offset in 1...12 {
                try canceller.render(reference: frame(at: start + offset, groups: 1, sample: 22))
            }
            _ = try canceller.process(capture: frame(at: start, groups: block))
            let bed: Int16 = index < overlapBlocks ? 11 : 0
            var expected = frame(at: start, groups: block, sample: bed).samples
            for offset in 1...12 { expected[offset] = 22 }
            #expect(lastRender.withLock { $0 } == expected)
            try canceller.render(reference: frame(at: start, groups: block, sample: 99))
        }
    }

    @Test func renderHistoryOverflowLatchesFailure() throws {
        let canceller = AEC3EchoCanceller(calls: AEC3NativeCalls(), executor: aec3Inline)
        try canceller.configure(format: format)
        let oversized = frame(at: 0, groups: AEC3Worker.maximumQueuedBlocks * block + 1)
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.render(reference: oversized) }
        #expect(canceller.diagnostics.requiresMasking)
        canceller.reset()
        try canceller.configure(format: format)
        for start in 0..<512 {
            try canceller.render(reference: frame(at: start, groups: 1))
        }
        let overflow = frame(at: 512, groups: 1)
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.render(reference: overflow) }
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.process(capture: overflow) }
    }

    private func frame(at start: Int, groups: Int, sample: Int16 = 0) -> EchoPCMFrame {
        EchoPCMFrame(format: format, startSample: Int64(start), samples: Array(repeating: sample, count: groups))
    }
}
