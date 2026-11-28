#if os(macOS)
import Darwin
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit

@Suite(.timeLimit(.minutes(1))) struct OwnerClipVoiceRaceTests {
    @Test(arguments: [true, false])
    func theDeadlineCanRunBetweenConsumerRecognitionAndPipelinePrivacyHandling(_ verified: Bool) async throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let started = """
            {"schema_version":1,"type":"session","session_id":"demo","sequence":1,"emitted_at_ms":0,
             "phase":"started","duck":{"version":3},
             "capabilities":{"activation":"finalized-turn","partials":false,"speakers":"enrolled","context":true}}
            """
        let consumer = try RightyoInputConsumer(host: nil, target: "tmux:demo", binding: "binding", session: "demo",
                                               duckActive: { false })
        let duck = AmbientDuckControl()
        _ = duck.observe(started: Data(started.utf8), write: { _ in true })
        _ = try await consumer.consume(RightyoInputEvent.decode(Data(started.utf8)))
        var pipeFD: [Int32] = [-1, -1]
        try #require(pipe(&pipeFD) == 0)
        defer { close(pipeFD[0]) }
        let worker = DispatchQueue(label: "synthetic.voice-entry")
        let writer = RightyoStdinWriter(input: pipeFD[1], exit: RightyoExitLatch(), timing: .init(), writer: worker)
        defer { writer.close(abandon: true) }
        let permission = try #require(duck.withPCMAdmission { $0.clipPermission(daemon: nil) })
        #expect(writer.startClip(clip, permission: permission))
        #expect(writer.write(Data([7, 8]), clipPermission: permission))
        worker.sync {}
        let spoken = Self.privacyTranscript(source: verified ? "voiceprint" : "label")
        let event = try RightyoInputEvent.decode(Data(spoken.utf8))
        _ = try await consumer.consume(event, onPrivacyEntry: duck.revokeClipPermission)
        // The pipeline has not read lastPrivacy or called reportDuck. The timer can decide now.
        clock.expire()
        #expect(await consumer.lastPrivacy == (verified ? .enter : .unverified))
        #expect(duck.withPCMAdmission(\.publicForClip) == !verified)
        #expect(await clip.result().reason == (verified ? "privacy" : "saved"))
        #expect(FileManager.default.fileExists(atPath: home.output.path) == !verified)
    }

    @Test func retiringChildRevokesAnArmedReplacementBeforeRouterPrivacyHandling() async throws {
        let worker = DispatchQueue(label: "synthetic.replacement-writer")
        let recognized = AsyncStream<Void>.makeStream()
        let transcript = Self.privacyTranscript(source: "voiceprint").replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\"sequence\":2", with: "\"sequence\":3")
        let rig = try await ClipRouterRig.make(worker: worker, voice: transcript,
                                             recognized: { recognized.continuation.finish() })
        defer { rig.fake.cleanUp() }
        let retiree = try rig.openVoiceGate()
        let router = rig.env.router
        let retiringPipeline = router.activePipeline
        await rig.replace(worker: worker)
        try #require(router.activePipeline !== retiringPipeline)
        #expect(router.liveRuns == 2)

        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        try router.reserveOwnerClip(clip)
        try router.armOwnerClip(clip)
        rig.feed([7, 8], sequence: 0)
        worker.sync {}

        let locked = ObservedCounter(), release = DispatchSemaphore(value: 0)
        DispatchQueue(label: "synthetic.parked-router").async {
            router.state.withLock { _ in
                locked.increment()
                _ = release.wait(timeout: .now() + .seconds(30))
            }
        }
        defer { release.signal() }
        await locked.wait()
        try retiree.write(contentsOf: Data([10]))
        for await _ in recognized.stream {}
        try Task.checkCancellation()
        // The retiring child's event was recognized while the router lock is still held.
        clock.expire()
        #expect(await clip.result() == .init(reason: "privacy", milliseconds: 1_000, bytes: 2))
        #expect(!FileManager.default.fileExists(atPath: home.output.path))
        release.signal()
        router.releaseOwnerClip(clip)
        await rig.finish()
    }

    @Test func recognizedVoiceEntryWinsWhileAReplacementIsAboutToArm() async throws {
        let worker = DispatchQueue(label: "synthetic.replacement-writer")
        let recognized = AsyncStream<Void>.makeStream()
        let transcript = Self.privacyTranscript(source: "voiceprint").replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\"sequence\":2", with: "\"sequence\":3")
        let rig = try await ClipRouterRig.make(worker: worker, voice: transcript,
                                             recognized: { recognized.continuation.finish() })
        defer { rig.fake.cleanUp() }
        let retiree = try rig.openVoiceGate()
        let retiringPipeline = rig.env.router.activePipeline
        await rig.replace(worker: worker)
        let router = rig.env.router
        try #require(router.activePipeline !== retiringPipeline)

        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let started = Mutex(false)
        let deadline = ClipTestClock()
        defer { deadline.expire() }
        let clock = OwnerClip.Clock(now: {
            started.withLock { $0 = true }
            return deadline.clock.now()
        }, waitUntil: deadline.clock.waitUntil)
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock)
        try router.reserveOwnerClip(clip)
        let beforeArm = ObservedCounter(), resumeArm = DispatchSemaphore(value: 0)
        defer { resumeArm.signal() }
        let arming = Task.detached {
            try RightyoStdinWriter.$beforeClipArm.withValue({
                beforeArm.increment()
                _ = resumeArm.wait(timeout: .now() + .seconds(30))
            }, operation: { try router.armOwnerClip(clip) })
        }
        await beforeArm.wait()
        try retiree.write(contentsOf: Data([10]))
        for await _ in recognized.stream {}
        resumeArm.signal()
        await #expect(throws: OwnerClip.Failure.privacy) { try await arming.value }
        #expect(!started.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: home.output.path))
        router.releaseOwnerClip(clip)
        await rig.finish()
    }

    private static func privacyTranscript(source: String) -> String {
        """
        {"schema_version":1,"type":"transcript","session_id":"demo","sequence":2,"emitted_at_ms":500,
         "role_source":"\(source)","turn":{"end_ms":500,"finalized":true,"overlap":false,"provenance":"live-microphone",
         "recognizer_id":"test","revision":1,"role":"owner","session_id":"demo","speaker_id":"Speaker A",
         "speaker_provenance":"diarization-utterance","start_ms":0,"text":"go private","utterance_id":"privacy-entry"}}
        """
    }
}
#endif
