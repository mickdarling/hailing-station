@testable import HailAEC3Canceller
import HailCore
import Testing

struct AEC3NativeAlignmentTests {
    @Test(arguments: [16_000, 32_000, 48_000], [1, 2])
    func pinnedPCMAlignment(rate: Int, channels: Int) throws {
        let format = EchoPCMFormat(sampleRate: rate, channels: channels)
        let block = rate / 100
        let lag = try #require(AEC3Native.pcmLagSamples[rate])
        let canceller = AEC3EchoCanceller(calls: AEC3NativeCalls(), executor: aec3Inline)
        try canceller.configure(format: format)
        let expectedSpread: [Int: Int64] = [16_000: 160, 32_000: 640, 48_000: 480]
        #expect(canceller.outputSpreadSamples == expectedSpread[rate])
        var maxTail: Int64 = 0
        var maxPreResponse: Int64 = 0
        // Cover filter-bank phases at both ends of the callback and around a 64-sample subband boundary.
        let subbandBoundary = 64 * (rate / 16_000)
        let phases = Array(0..<6) + Array((subbandBoundary - 2)..<(subbandBoundary + 4)) + Array((block - 6)..<block)
        for phase in phases {
            let native = try AEC3Native(format: format, calls: AEC3NativeCalls())
            let silence = Array(repeating: Int16(0), count: block * channels)
            let impulsePosition = 24 * block + phase
            var output: [Int16] = []
            for start in stride(from: 0, to: 40 * block, by: block) {
                var capture = silence
                if (start..<(start + block)).contains(impulsePosition) {
                    for channel in 0..<channels {
                        capture[phase * channels + channel] = channel == 0 ? 25_000 : -20_000
                    }
                }
                _ = try native.process(reference: silence, capture: &capture)
                output += capture
            }
            for channel in 0..<channels {
                let pcm = stride(from: channel, to: output.count, by: channels).map { output[$0] }
                let peak = try #require(pcm.indices.max { abs(Int(pcm[$0])) < abs(Int(pcm[$1])) })
                #expect(abs(Int(pcm[peak])) > 10_000)
                #expect(Int64(peak - impulsePosition) == lag)
                let first = try #require(pcm.firstIndex { $0 != 0 })
                let last = try #require(pcm.lastIndex { $0 != 0 })
                maxPreResponse = max(maxPreResponse, Int64(peak - first))
                maxTail = max(maxTail, Int64(last - peak))
            }
        }
        #expect(maxTail < canceller.outputSpreadSamples)
        #expect(maxPreResponse <= canceller.outputLookbehindSamples)
        print("AEC3 impulse rate=\(rate) channels=\(channels) pre_response=\(maxPreResponse) tail=\(maxTail)")
    }

    @Test(arguments: [16_000, 32_000, 48_000])
    func steadyStateMasksMarkerAndItsSpread(rate: Int) throws {
        let format = EchoPCMFormat(sampleRate: rate, channels: 1)
        let block = rate / 100
        let marker = 27 * block + 1
        let mask = Int64(marker)..<Int64(marker + 1)
        let before = AEC3EchoCanceller(calls: AEC3NativeCalls(), executor: aec3Inline)
        let after = AEC3EchoCanceller(calls: AEC3NativeCalls(), executor: aec3Inline)
        try before.configure(format: format)
        try after.configure(format: format)
        let maskStart = mask.lowerBound - after.outputLookbehindSamples
        let maskEnd = mask.upperBound + after.outputSpreadSamples
        let extendedMask = maskStart..<maskEnd
        var forwardTailDetected = false
        var precursorDetected = false
        var markerDetected = false
        for start in stride(from: 0, to: 40 * block, by: block) {
            let silence = [Int16](repeating: 0, count: block)
            var capture = silence
            // Admit the marker in this fixture to exercise the returned-interval guard itself.
            if (start..<(start + block)).contains(marker) { capture[marker - start] = 25_000 }
            let baseline = try before.process(capture: EchoPCMFrame(format: format, startSample: Int64(start),
                                                                  samples: silence))
            let marked = try after.process(capture: EchoPCMFrame(format: format, startSample: Int64(start),
                                                                samples: capture))
            #expect(marked.diagnostics == baseline.diagnostics)
            #expect(marked.frame.startSample == baseline.frame.startSample)
            if start >= 26 * block { #expect(marked.diagnostics.state == .ready) }
            for (offset, sample) in marked.frame.samples.enumerated() where sample != baseline.frame.samples[offset] {
                let position = marked.frame.startSample + Int64(offset)
                let masked = extendedMask.contains(position)
                let cleanSample = baseline.frame.samples[offset]
                #expect((masked ? 0 : sample) == (masked ? 0 : cleanSample))
                if mask.contains(position) { markerDetected = true }
                if position >= mask.upperBound { forwardTailDetected = true }
                if position < mask.lowerBound { precursorDetected = true }
            }
        }
        #expect(markerDetected)
        #expect(forwardTailDetected == (rate != 16_000))
        #expect(precursorDetected == (rate != 16_000))
    }

    @Test(arguments: [16_000, 32_000, 48_000], [-2, 2])
    func nativePCMDoesNotCarryMaskedMarkersAcrossBoundaries(rate: Int, gapInBlocks: Int) throws {
        let block = rate / 100
        let format = EchoPCMFormat(sampleRate: rate, channels: 1)
        let latencyByRate = [16_000: 288, 32_000: 580, 48_000: 910]
        let latency = try #require(latencyByRate[rate])
        let baseline = try runBoundaries(format, latency: latency, gap: gapInBlocks * block, preMarkers: false)
        let marked = try runBoundaries(format, latency: latency, gap: gapInBlocks * block, preMarkers: true)
        #expect(marked == baseline)

        let postWarmUp = 24 * block + 1
        let postDiscontinuity = 33 * block + gapInBlocks * block + 27 * block + 2
        for position in [postWarmUp, postDiscontinuity].map(Int64.init) {
            let frame = try #require(marked.first {
                $0.startSample <= position && ($0.endSample ?? .min) > position
            })
            #expect(frame.samples[Int(position - frame.startSample)] < -10_000)
        }
    }

    private func runBoundaries(_ format: EchoPCMFormat, latency: Int, gap: Int, preMarkers: Bool)
        throws -> [EchoPCMFrame] {
        let block = format.sampleRate / 100
        let canceller = AEC3EchoCanceller(calls: AEC3NativeCalls(), executor: aec3Inline)
        try canceller.configure(format: format)
        #expect(canceller.outputLatencySamples == Int64(latency))
        let first = try runSegment(canceller, format: format, origin: 0, discontinuous: false, preMarkers: preMarkers)
        let second = try runSegment(canceller, format: format, origin: 33 * block + gap,
                                    discontinuous: true, preMarkers: preMarkers)
        return first + second
    }

    private func runSegment(_ canceller: AEC3EchoCanceller, format: EchoPCMFormat, origin: Int,
                            discontinuous: Bool, preMarkers: Bool) throws -> [EchoPCMFrame] {
        let block = format.sampleRate / 100
        let boundary = discontinuous ? 24 * block + 1 : 20 * block
        let firstSize = discontinuous ? boundary : block
        let end = 33 * block
        var capture = [Int16](repeating: 0, count: end)
        capture[boundary + (discontinuous ? 3 : 4) * block + 1] = -25_000
        if preMarkers {
            capture[boundary - 1] = 30_000
            // This marker is still pending at the gap or overlap.
            if !discontinuous { capture[end - 2] = 27_000 }
        }

        var ready: [EchoPCMFrame] = []
        let starts = [0] + stride(from: firstSize, to: end, by: block)
        for start in starts {
            let stop = start == 0 ? firstSize : min(start + block, end)
            let input = EchoPCMFrame(format: format, startSample: Int64(origin + start),
                                     samples: Array(capture[start..<stop]))
            let result = try canceller.process(capture: input)
            #expect(result.frame.startSample == input.startSample - canceller.outputLatencySamples)
            #expect(result.frame.samples.count == input.samples.count)
            if result.diagnostics.requiresMasking {
                #expect(result.frame.samples.allSatisfy { $0 == 0 })
            } else {
                #expect(result.frame.startSample >= Int64(origin + boundary))
                ready.append(result.frame)
            }
        }
        return ready
    }
}
