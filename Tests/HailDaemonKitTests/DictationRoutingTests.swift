#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit
@testable import HailTestSupport

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget)
struct DictationRoutingTests {
    /// A segment within the fixture's [1000, 2000) request reaches the running child under dictation.
    /// Stop dictating before EOF. The next public stream uses the same listener and target.
    @Test func loopbackMarksAtAdmissionAndResumesWithoutReconnecting() async throws {
        let fake = try FakeRightyo(ambientEchoAtEOF)
        defer { fake.cleanUp() }
        try fake.install(fixture: "tool-events.jsonl")
        let source = FakeDictationSource()
        let env = try await ambientRig(fake, timing: .init(eofGrace: 20, termGrace: 20, backlogAge: 60),
                                       dictation: source.monitor())
        let pair = try await FallbackSocketPair.boundedConnect(port: env.port, selecting: [RecipientTestRig.target])
        defer { pair.close() }
        for suppressed in [true, false] {
            let stream = UUID()
            source.set(suppressed)
            for sequence in 0..<12 {
                try await recipientSocketSend(audio(stream, sequence), on: pair.sockets[0])
            }
            try await pair.boundedBarrier(step: "first 1200 ms admitted")
            source.set(false)
            try await recipientSocketSend(audio(stream, 12, final: true), on: pair.sockets[0])
            try await pair.boundedBarrier(step: "final segment")
            await settle(env.router, step: "delayed request processed")
            #expect(try fake.recorded("stdin-bytes.txt") == "41600\n")
            #expect(await env.rig.adapter.contexts.count == (suppressed ? 0 : 1))
        }
        await env.listener.stop(reason: "synthetic test complete")
        #expect(source.inputs.isEmpty && source.list == nil)
    }

    @Test func recordingBeginsWhileShowingHeardTurn() async throws {
        let source = FakeDictationSource(), dispatcher = RecordingAmbientDispatcher()
        let acks = Mutex(0)
        let step = RightyoAmbientDispatchStep(
            connection: UUID(), dispatcher: dispatcher, dictation: source.monitor(),
            acknowledge: { acks.withLock { $0 += 1 } }, heard: { await source.set(true) })
        await #expect(throws: DictationStarted.self) {
            try await step.dispatch(text: "synthetic", target: "tmux:test", binding: "pinned")
        }
        #expect(acks.withLock { $0 } == 0)
        #expect(await dispatcher.requests.isEmpty)
    }

    @Test func evictedDictationAndGapFillDoNotShiftLaterSpans() throws {
        var descriptors: [Int32] = [0, 0]
        try #require(pipe(&descriptors) == 0)
        defer { close(descriptors[0]) }
        let worker = DispatchQueue(label: "synthetic.dictation.gap")
        worker.suspend()
        let writer = RightyoStdinWriter(input: descriptors[1], exit: RightyoExitLatch(),
                                       timing: .init(backlogBytes: 6_400, backlogAge: 60), writer: worker)
        let pcm = Data(repeating: 3, count: 3_200)
        #expect(writer.write(pcm, dictating: true))
        #expect(writer.write(pcm))
        #expect(writer.write(pcm, leadingSilenceBytes: 3_200, dictating: true))
        writer.close(abandon: false)
        worker.resume()
        worker.sync {}
        #expect(writer.counters.droppedChunks == 1)
        let spans = writer.dictation
        #expect(!spans.overlaps(start: 0, end: 200))
        #expect(spans.overlaps(start: 199, end: 201))
        #expect(spans.overlaps(start: 299, end: 350))
        #expect(!spans.overlaps(start: 300, end: 400))
    }
}
#endif
