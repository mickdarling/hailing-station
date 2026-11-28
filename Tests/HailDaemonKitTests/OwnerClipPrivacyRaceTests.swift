#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget) struct OwnerClipPrivacyRaceTests {
    @Test func aDifferentConnectionsPrearmInvalidatesBothQueuedAndHeldPCM() async throws {
        let worker = DispatchQueue(label: "synthetic.cross-connection")
        let rig = try await ClipRouterRig.make(worker: worker)
        defer { rig.fake.cleanUp() }
        let router = rig.env.router, other = UUID()
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let notices = ObservedGate()
        router.mediaNotices.enqueue { await notices.pause() }
        await notices.arrivals.wait()
        do {
            let clock = ClipTestClock()
            let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
            try withPausedClipWriter(worker) {
                rig.feed([1, 2], sequence: 0)
                router.ambientPrivacyPreArm(connection: other)
                #expect(router.duckMode(connection: other))
                let refused = try OwnerClip(seconds: 1, name: "blocked", home: home.root)
                #expect(throws: OwnerClip.Failure.privacy) { try router.reserveOwnerClip(refused) }
                rig.feed([3, 4], sequence: 1)
                router.ambientPrivacy(false, connection: other)
                #expect(!router.duckMode(connection: other))
                try router.reserveOwnerClip(clip)
                try router.armOwnerClip(clip)
                rig.feed([5, 6], sequence: 2)
            }
            clock.expire()
            #expect(await clip.result().saved)
            #expect(try Data(contentsOf: home.output).dropFirst(44) == Data([5, 6]))
            #expect(router.activePipeline?.counters.writtenBytes == 6)
            router.releaseOwnerClip(clip)
        } catch {
            await notices.releaseAll()
            await rig.finish()
            throw error
        }
        await notices.releaseAll()
        await rig.finish()
    }

    @Test func repeatedMediaOffKeepsTheClipArmed() async throws {
        let worker = DispatchQueue(label: "synthetic.unchanged-mode")
        let rig = try await ClipRouterRig.make(worker: worker)
        defer { rig.fake.cleanUp() }
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let router = rig.env.router
        try router.reserveOwnerClip(clip)
        try router.armOwnerClip(clip)
        rig.feed([1, 2], sequence: 0)
        worker.sync {}
        #expect(router.setMedia(false, connection: rig.connection, reason: "voice") == 1)
        rig.feed([3, 4], sequence: 1)
        worker.sync {}
        clock.expire()
        #expect(await clip.result().saved)
        #expect(try Data(contentsOf: home.output).dropFirst(44) == Data([1, 2, 3, 4]))
        router.releaseOwnerClip(clip)
        await rig.finish()
    }
}

/// Fake child ready after its status event. Router admissions and the manual writer queue establish ordering.
struct ClipRouterRig {
    let fake: FakeRightyo
    let env: AmbientWiringRig
    private let ready: ObservedCounter
    let connection = UUID(), stream = UUID()

    static func make(worker: DispatchQueue, voice: String? = nil,
                     recognized: (@Sendable () -> Void)? = nil) async throws -> Self {
        let fake = try FakeRightyo(voice == nil ? AmbientPrivacySwitchTests.script() : retiringVoiceScript)
        if let voice {
            try #require(mkfifo(fake.directory.appendingPathComponent("voice-gate").path, 0o600) == 0)
            try Data((voice + "\n").utf8).write(to: fake.directory.appendingPathComponent("voice.jsonl"))
        }
        try fake.install(fixture: "enrolled-formed-request.jsonl")
        let ready = ObservedCounter()
        let env = try await ambientRig(fake, timing: .init(eofGrace: 20, termGrace: 20, backlogAge: 60),
                                       replyControl: true, onEvent: { event in
            if event.event == "ambient_duck_confirmed", event.detail == AmbientPrivacySwitchTests.statusOff {
                ready.increment()
            }
        }, clipVoiceEntryRecognized: recognized)
        let rig = Self(fake: fake, env: env, ready: ready)
        await rig.start(worker: worker)
        return rig
    }

    private static let retiringVoiceScript = #"""
        first=false
        if /bin/mkdir first-child 2>/dev/null; then first=true; fi
        /usr/bin/sed -n -e '1p' events.jsonl |
            /usr/bin/sed -e "s/formed-demo/$7/g" -e 's/"phase": "started"/"phase": "started", "duck": {"version": 3}/'
        \#(AmbientPrivacyEventTests.line("status", sequence: 2, at: 0))
        if "$first"; then
            IFS= read -r unused < voice-gate
            /usr/bin/sed -e "s/demo/$7/g" voice.jsonl
        fi
        /bin/cat > /dev/null
        /usr/bin/sed -n -e '$p' events.jsonl | /usr/bin/sed -e "s/formed-demo/$7/g"
        """#

    func openVoiceGate() throws -> FileHandle {
        let gate = fake.directory.appendingPathComponent("voice-gate")
        let descriptor = open(gate.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        try #require(descriptor >= 0)
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func start(worker: DispatchQueue) async {
        let count = ready.count
        RightyoStdinWriter.$executionQueue.withValue(worker) {
            let target = RecipientTestRig.target
            let policy = env.rig.host.targetPolicy.snapshot(for: target)
            let scope = AmbientStreamScope(target: target, selection: nil, binding: "reply-binding",
                                           policyGeneration: policy)
            env.router.ambientAudio(.started(stream: stream, connection: connection, scope: scope))
        }
        await ready.wait(for: count + 1)
    }

    func replace(worker: DispatchQueue) async {
        env.router.ambientAudio(.ended(stream: stream, reason: .final))
        await start(worker: worker)
    }

    func feed(_ bytes: [UInt8], sequence: Int) {
        env.router.ambientAudio(.segment(stream: stream, sequence: sequence, bytes: Data(bytes)))
    }

    func finish() async {
        env.router.ambientAudio(.ended(stream: stream, reason: .final))
        await env.listener.stop(reason: "synthetic recorder test complete")
    }
}
#endif
