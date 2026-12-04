@testable import HailAEC3Canceller
import HailCore
import Testing

struct AEC3TimelineTests {
    private let format = EchoPCMFormat(sampleRate: 16_000, channels: 2)
    private let block = 160

    @Test func irregularStereoCallbacksMatchAlignedOutputAndRepeatExactly() throws {
        let signal = AEC3TestSignal(rate: 32_000, channels: 2, seconds: 4)
        let aligned = try signal.run(captureSizes: [320], renderSizes: [320])
        let captureSizes = [43, 751, 17, 101, 828, 500, 297, 663]
        let renderSizes = [9, 812, 143, 611, 2]
        // Keep the due callback boundaries the same during the health transition.
        // A callback covering both warming and ready samples must mask the entire interval.
        let irregular = try signal.run(captureSizes: captureSizes, renderSizes: renderSizes, alignedPrefix: 64_000)
        let repeated = try signal.run(captureSizes: captureSizes, renderSizes: renderSizes, alignedPrefix: 64_000)
        let framingMatches = irregular == aligned
        let deterministic = repeated == irregular
        #expect(framingMatches)
        #expect(deterministic)
        #expect(irregular.suffix(32_000).contains { $0 != 0 })
    }

    @Test func renderUsesPerChannelPositionsAndFillsUncoveredPositionsWithSilence() throws {
        var calls = AEC3NativeCalls()
        let log = RenderLog()
        calls.render = { _, pointer, count in
            log.blocks.append(Array(UnsafeBufferPointer(start: pointer, count: count)))
            return 0
        }
        let canceller = AEC3EchoCanceller(calls: calls)
        try canceller.configure(format: format)
        try canceller.render(reference: frame(at: 103, groups: 5, sample: 222))
        try canceller.render(reference: frame(at: 72, groups: 5, sample: 111))
        let first = try canceller.process(capture: frame(at: 75, groups: 29))
        #expect(first.frame.startSample == -85)
        #expect(first.diagnostics.requiresMasking)
        #expect(log.blocks.isEmpty)
        _ = try canceller.process(capture: frame(at: 104, groups: block - 29))
        try canceller.render(reference: frame(at: 75, groups: block, sample: 999))
        _ = try canceller.process(capture: frame(at: 235, groups: block))
        var expected = [Int16](repeating: 0, count: 2 * block)
        expected.replaceSubrange(0..<4, with: [111, -111, 111, -111])
        expected.replaceSubrange(56..<66, with: Array(repeating: [Int16(222), -222], count: 5).flatMap { $0 })
        #expect(log.blocks == [expected, Array(repeating: 0, count: block * 2)])
    }

    @Test func mixedWarmUpAndReadyCallbackIsSilenceAndRetiresItsReadyPortion() throws {
        let canceller = try identityProbe()
        let first = try canceller.process(capture: frame(at: 0, groups: 21 * block + 17, sample: 14))
        #expect(canceller.diagnostics.state == .ready)
        #expect(first.diagnostics.state == .outputUnavailable)
        #expect(first.diagnostics.coarseERLEDecibels == nil)
        #expect(first.frame.samples.allSatisfy { $0 == 0 })
        let second = try canceller.process(capture: frame(at: 21 * block + 17, groups: block, sample: 29))
        #expect(second.frame.startSample == first.frame.endSample)
        #expect(second.frame.samples == frame(at: 20 * block + 17, groups: block, sample: 14).samples)
        #expect(second.diagnostics.state == .ready)
        #expect(second.diagnostics.coarseERLEDecibels == nil)
    }

    @Test(arguments: [4_000, 200])
    func gapAndOverlapRetirePendingCaptureAndRender(newOrigin: Int) throws {
        let canceller = try identityProbe()
        _ = try canceller.process(capture: frame(at: 0, groups: 22 * block, sample: 81))
        try canceller.render(reference: frame(at: newOrigin, groups: 25 * block, sample: 600))
        let count = 22 * block + 21
        let first = try canceller.process(capture: frame(at: newOrigin, groups: count, sample: 72))
        let second = try canceller.process(capture: frame(at: newOrigin + count, groups: block, sample: 46))
        for result in [first, second] {
            #expect(result.diagnostics.requiresMasking)
            #expect(result.frame.samples.allSatisfy { $0 == 0 })
        }
        let third = try canceller.process(capture: frame(at: newOrigin + count + block, groups: block * 2, sample: 34))
        #expect(third.frame.startSample == Int64(newOrigin + count))
        #expect(third.diagnostics.state == .ready)
        #expect(third.diagnostics.coarseERLEDecibels == nil)
        #expect(third.frame.samples == frame(at: 0, groups: block, sample: 46).samples
                + frame(at: 0, groups: block, sample: 34).samples)
    }

    @Test func resetAndReconfigureStartFreshWithTheNewLatency() throws {
        let canceller = try identityProbe()
        _ = try canceller.process(capture: frame(at: 0, groups: 22 * block, sample: 81))
        canceller.reset()
        #expect(canceller.outputLatencySamples == 0)
        #expect(canceller.diagnostics == EchoDiagnostics(state: .unconfigured))
        try canceller.configure(format: format)
        let reused = try canceller.process(capture: frame(at: 0, groups: block))
        #expect(reused.diagnostics == EchoDiagnostics(state: .adapting, estimatedDelayMilliseconds: 80))
        #expect(reused.frame.samples.allSatisfy { $0 == 0 })

        let format = EchoPCMFormat(sampleRate: 48_000, channels: 1)
        try canceller.configure(format: format)
        #expect(canceller.outputLatencySamples == 480)
        #expect(canceller.diagnostics == EchoDiagnostics(state: .adapting))
        let next = EchoPCMFrame(format: format, startSample: 0, samples: [44])
        let output = try canceller.process(capture: next)
        #expect(output.frame == EchoPCMFrame(format: format, startSample: -480, samples: [0]))
        #expect(output.diagnostics.requiresMasking)
    }

    private func identityProbe() throws -> AEC3EchoCanceller {
        var calls = AEC3NativeCalls()
        calls.render = { _, _, _ in 0 }
        calls.capture = { _, _, _ in 0 }
        calls.delay = { _ in 80 }
        let canceller = AEC3EchoCanceller(calls: calls)
        try canceller.configure(format: format)
        return canceller
    }

    private func frame(at start: Int, groups: Int, sample: Int16 = 0) -> EchoPCMFrame {
        let samples = Array(repeating: [sample, -sample], count: groups).flatMap { $0 }
        return EchoPCMFrame(format: format, startSample: Int64(start), samples: samples)
    }
}

private final class RenderLog {
    var blocks: [[Int16]] = []
}
