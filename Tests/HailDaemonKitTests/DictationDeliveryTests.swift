#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit
@testable import HailTestSupport

/// The child consumes all synthetic PCM before emitting any turn. The two fixture spans are
/// [0, 500) (overheard) and [1000, 2000) (addressed, with the first turn in its formed prompt).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget)
struct DictationDeliveryTests {
    private final class Recorder: Sendable {
        let dispatcher = RecordingAmbientDispatcher()
        private let signals = Mutex<[String]>([])
        var events: [String] { signals.withLock { $0 } }
        func note(_ event: String) { signals.withLock { $0.append(event) } }

        func pipeline(_ fake: FakeRightyo, monitor: DictationInputMonitor,
                      privateStart: Bool = false) throws -> RightyoAmbientPipeline {
            var config = RightyoAmbientPipeline.Configuration(
                executable: fake.executable, config: fake.config, target: "tmux:demo", binding: "pinned",
                connection: UUID(), allowSynthetic: true,
                timing: .init(eofGrace: 20, termGrace: 20, backlogBytes: 256_000, backlogAge: 60))
            config.dictation = monitor
            config.onAcknowledge = { _ in self.note("ack") }
            config.onHeard = { _ in self.note("heard") }
            config.onOverheard = { _, _, _ in self.note("overheard") }
            config.onVoiceDuck = { self.note($0 == .enter ? "enter" : "privacy") }
            config.startPrivate = privateStart
            config.replyControl = privateStart
            return try RightyoAmbientPipeline(configuration: config, dispatcher: dispatcher)
        }
    }

    private static let script = #"""
    /bin/cat > audio.raw
    /usr/bin/sed -e "s/formed-demo/$7/g" events.jsonl
    """#

    @Test func activeInputWithholdsAllRelaysAndStillForwardsFullPCM() async throws {
        let fake = try AmbientPrivacyAudioGateTests.fake(Self.script)
        defer { fake.cleanUp() }
        let source = FakeDictationSource(), recorder = Recorder()
        let pipeline = try recorder.pipeline(fake, monitor: source.monitor())
        source.set(true)
        let pcm = Data(repeating: 47, count: 64_000)
        #expect(pipeline.send(audio: pcm))
        pipeline.finishInput()
        let result = try await pipeline.run()
        #expect(AmbientPrivacyAudioGateTests.heard(fake) == pcm)
        #expect(result.delivered == 0 && recorder.events.isEmpty)
        #expect(await recorder.dispatcher.requests.isEmpty)
        #expect(!pipeline.privacyControl.active)
    }

    @Test(arguments: [0..<10, 9..<11, 12..<14, 19..<20, 20..<21])
    func delayedAndStraddlingTurnsNeverResurfaceAfterStop(_ recording: Range<Int>) async throws {
        let fake = try AmbientPrivacyAudioGateTests.fake(Self.script)
        defer { fake.cleanUp() }
        let source = FakeDictationSource(), recorder = Recorder()
        let pipeline = try recorder.pipeline(fake, monitor: source.monitor())
        for sequence in 0..<21 {
            source.set(recording.contains(sequence))
            #expect(pipeline.send(audio: Data(repeating: 23, count: 3_200)))
        }
        source.set(false)
        pipeline.finishInput()
        let result = try await pipeline.run()
        #expect(result.child.writtenBytes == 67_200)
        let requests = await recorder.dispatcher.requests
        if recording.overlaps(10..<20) {
            #expect(requests.isEmpty && recorder.events == ["overheard"])
        } else {
            let delivered = try #require(requests.first)
            #expect(requests.count == 1 && delivered.text.contains("archive the project"))
            if recording.lowerBound == 0 {
                #expect(recorder.events == ["heard", "ack"])
                #expect(!delivered.text.contains("project is finished"))
                #expect(!delivered.text.contains(RightyoInputEvent.rawTurnsMarker))
            } else {
                #expect(recorder.events == ["overheard", "heard", "ack"])
                #expect(delivered.text.contains("project is finished"))
            }
        }
    }

    @Test func suppressedRequestDoesNotAuthorizeItsLaterFollowUp() async throws {
        let fake = try FakeRightyo(#"""
        /bin/cat > /dev/null
        /usr/bin/sed -e "s/conversation-test/$7/g" events.jsonl
        """#)
        defer { fake.cleanUp() }
        try fake.install(fixture: "conversation-producer-follow-up.jsonl")
        let source = FakeDictationSource(), recorder = Recorder()
        let pipeline = try recorder.pipeline(fake, monitor: source.monitor())
        // A segment tagged at admission can drain from the router queue after input has stopped.
        #expect(pipeline.send(audio: Data(repeating: 1, count: 3_200), sequence: 0, dictating: true).accepted)
        pipeline.finishInput()
        let result = try await pipeline.run()
        #expect(result.delivered == 0 && recorder.events == ["overheard", "overheard"])
        #expect(await recorder.dispatcher.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func verifiedPrivacyEntrySurvivesDictationHold(overlap: Bool) async throws {
        let script = AmbientPrivacyEntryTests.fixture(saying: "privacy mode", advertises: true)
        let fake = try AmbientPrivacyAudioGateTests.fake("/bin/cat > /dev/null\n" + script)
        defer { fake.cleanUp() }
        let source = FakeDictationSource(), recorder = Recorder()
        let pipeline = try recorder.pipeline(fake, monitor: source.monitor())

        // The owner's command spans [1000, 2000). Stop halfway through it, or start just
        // after it ends. The child emits the transcript and its request only after EOF.
        source.set(overlap)
        #expect(pipeline.send(audio: Data(repeating: 1, count: 48_000)))
        source.set(false)
        #expect(pipeline.send(audio: Data(repeating: 1, count: 16_000)))
        source.set(!overlap)
        pipeline.finishInput()
        let result = try await pipeline.run()
        #expect(result.child.writtenBytes == 64_000)
        #expect(recorder.events == ["enter"])
        #expect(result.delivered == 0)
        #expect(await recorder.dispatcher.requests.isEmpty)
    }

    @Test func privacyStaysOnAcrossBothEdgesAndStillRequiresChildProof() async throws {
        let fake = try AmbientPrivacyAudioGateTests.fake(#"""
        /bin/cat > audio.raw
        /usr/bin/sed -e "s/formed-demo/$7/g" \
          -e 's/"phase": "started"/"duck": {"version": 3, "private": true}, "phase": "started"/' events.jsonl
        """#)
        defer { fake.cleanUp() }
        let source = FakeDictationSource(), recorder = Recorder()
        let pipeline = try recorder.pipeline(fake, monitor: source.monitor(), privateStart: true)
        for active in [true, false] {
            source.set(active)
            #expect(pipeline.privacyControl.active)
            #expect(pipeline.send(audio: Data(repeating: 1, count: 3_200)))
        }
        pipeline.finishInput()
        let result = try await pipeline.run()
        #expect(result.child.writtenBytes == 0 && pipeline.privacyControl.active)
        #expect(result.delivered == 0 && recorder.events.isEmpty)
        #expect(await recorder.dispatcher.requests.isEmpty)
    }

    @Test func suppressedRecordsStillRequireValidCorrelation() async throws {
        let fixture = RightyoInputConsumerTests()
        let consumer = try RightyoInputConsumer(host: nil, target: "tmux:test", binding: "pinned",
                                               session: fixture.session)
        _ = try await consumer.consume(fixture.start())
        await #expect(throws: RightyoInputError.invalidEvent) {
            try await consumer.consume(fixture.request(), hold: true, withheld: [])
        }
    }
}
#endif
