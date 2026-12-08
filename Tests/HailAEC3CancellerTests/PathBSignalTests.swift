#if os(macOS)
import Foundation
import HailAEC3Canceller
import Testing
@testable import HailCore

@Suite(.serialized)
@MainActor
struct PathBSignalTests {
    @Test func testMacAEC3SuppressesEchoAndPreservesNearEnd() async throws {
        let signal = AEC3TestSignal(rate: 16_000, seconds: 14, doubleTalk: true)
        let mic = signal.capture
        let input = try await run(mic, playing: false, baseline: true)
        let near = try await run(signal.near, playing: false, baseline: true)
        let masked = try await run(mic, playing: true, baseline: true)
        let cleaned = try await run(mic, playing: true, baseline: false, render: signal.reference)
        let echoOnly = indices(in: 61..<89)
        let doubleTalk = indices(in: 104..<126)
        try #require(cleaned.count == input.count && input.count == near.count && near.count == masked.count)
        #expect(masked.allSatisfy { $0 == 0 })
        let reduction = 10 * log10(power(input, at: echoOnly) / power(cleaned, at: echoOnly))
        let nearGain = projection(cleaned, onto: near, at: doubleTalk)
        let echo = zip(input, near).map { Int16(clamping: Int($0) - Int($1)) }
        let remaining = zip(cleaned, near).map { Int16(clamping: Int(Double($0) - nearGain * Double($1))) }
        let echoReduction = -20 * log10(abs(projection(remaining, onto: echo, at: doubleTalk)))
        print(String(format: "Path B wire ERLE %.2f dB, double-talk echo %.2f dB, near gain %.2f dB",
                     reduction, echoReduction, 20 * log10(nearGain)))
        #expect(reduction.isFinite && reduction >= 6)
        #expect(echoReduction >= 6)
        #expect(nearGain >= pow(10, -3.0 / 20.0))
    }

    private func run(_ pcm: [Int16], playing: Bool, baseline: Bool, render: [Int16] = []) async throws -> [Int16] {
        let fixture = PathBFixture(baseline: baseline) { AEC3EchoCanceller() }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        if playing { fixture.beginReply() }
        // Each callback crosses the real encoder turn before the next microphone callback is issued.
        for packet in 0..<(pcm.count / 1_600) {
            if !baseline, packet > 0 {
                let end = min((packet + 1) * 4_800 + 960, render.count * 3)
                try fixture.render(through: end) { render[$0] }
            }
            try fixture.mic { pcm[$0] }
            try await fixture.waitForEncode(packet + 1)
        }
        await streamer.stop()
        if !baseline { #expect(fixture.factoryCalls == 1) }
        return await fixture.wire.payloads.flatMap { $0.pathBSamples }
    }

    // Use a fixed interior interval of every packet. The last few milliseconds depend on capture
    // beyond this callback, which is intentionally withheld at its encoder turn.
    private func indices(in packets: Range<Int>) -> [Int] {
        packets.flatMap { packet in
            let start = packet * 1_600
            return Array((start + 200)..<(start + 1_270))
        }
    }

    private func power(_ pcm: [Int16], at indices: [Int]) -> Double {
        indices.reduce(0.0) { $0 + Double(pcm[$1]) * Double(pcm[$1]) }
    }

    private func projection(_ pcm: [Int16], onto source: [Int16], at indices: [Int]) -> Double {
        let cross = indices.reduce(0.0) { $0 + Double(pcm[$1]) * Double(source[$1]) }
        return cross / power(source, at: indices)
    }
}
#endif
