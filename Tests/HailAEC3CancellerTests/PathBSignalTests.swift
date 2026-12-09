#if os(macOS)
import Foundation
import Synchronization
@testable import HailAEC3Canceller
import Testing
@testable import HailCore

extension PathBTests.Signal {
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
        let publications = SignalPublications()
        let fixture = PathBFixture(baseline: baseline) { SignalWorker(publications: publications) }
        fixture.watchesForCaptureStall = false
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        if playing { fixture.beginReply() }
        if !baseline { try await fixture.warmUpReply(encoding: 1) { pcm[$0] } }
        // Each callback crosses the real encoder before the next callback is issued. For
        // the cleaned control, run the native worker inline on the optional producer.
        for packet in (baseline ? 0 : 1)..<(pcm.count / 1_600) {
            let turn = packet + 1
            let published = publications.count.load(ordering: .acquiring)
            if !baseline {
                await fixture.wire.pause(on: turn)
                try fixture.render(through: turn * 4_800 + 960) { render.indices.contains($0) ? render[$0] : 0 }
            }
            try fixture.mic { pcm[$0] }
            if baseline {
                try await fixture.waitForEncode(turn)
            } else {
                try await fixture.encodeAfterReady(turn) { publications.count.load(ordering: .acquiring) > published }
            }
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

    private final class SignalPublications: Sendable {
        let count = Atomic(0)
    }

    private final class SignalWorker: LiveFrameEchoCanceller {
        private let native = AEC3EchoCanceller(calls: .init(), executor: { $0() })
        private let publications: SignalPublications
        private var requested = 0

        init(publications: SignalPublications) { self.publications = publications }

        var diagnostics: EchoDiagnostics {
            // This producer turn follows the turn that installed the requested reader.
            publications.count.store(requested, ordering: .releasing)
            return native.diagnostics
        }
        var outputLatencySamples: Int64 { native.outputLatencySamples }
        var outputSpreadSamples: Int64 { native.outputSpreadSamples }
        var outputLookbehindSamples: Int64 { native.outputLookbehindSamples }

        func configure(format: EchoPCMFormat) throws(EchoCancellerError) { try native.configure(format: format) }
        func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError) {
            try native.configureForLive(format: format)
        }
        func render(reference: EchoPCMFrame) throws(EchoCancellerError) { try native.render(reference: reference) }
        func submit(capture: EchoPCMFrame) throws(EchoCancellerError) { try native.submit(capture: capture) }
        func process(capture: EchoPCMFrame) throws(EchoCancellerError)
            -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) { try native.process(capture: capture) }
        func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame] {
            requested += 1
            return native.readyReader()
        }
        func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
            try native.retireReady(in: interval)
        }
        func reset() { native.reset() }
    }
}
#endif
