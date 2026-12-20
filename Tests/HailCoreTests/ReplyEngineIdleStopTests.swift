import AVFAudio
import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite struct ReplyEngineIdleStopTests {
    @Test func routeLossRetiresFrozenBuffersBeforeTheNextReply() throws {
        let rig = ReplyIdleRig()
        try rig.play()
        rig.graph.isRunning = false
        try rig.play(firstSample: 8_192)
        rig.graph.drain()
        #expect(rig.graph.starts == 2)
        #expect(rig.graph.renderedFirstSamples == [0, 0.25, 0])
        rig.clock.advance(.seconds(3))
        #expect(rig.graph.idleStops == 1)
    }

    @Test func stopsOnlyAfterTheGraceAndRestartsBeforeTheFirstSample() throws {
        let rig = ReplyIdleRig()
        try rig.play()
        rig.graph.drain()
        rig.clock.advance(.milliseconds(2_499))
        #expect(rig.graph.idleStops == 0)
        rig.clock.advance(.milliseconds(1))
        #expect(rig.graph.idleStops == 1)

        try rig.play(firstSample: 8_192)
        rig.graph.drain()
        #expect(rig.activations == 2)
        #expect(rig.graph.starts == 2)
        #expect(rig.graph.renderedFirstSamples.suffix(3) == [0, 0.25, 0])
    }

    @Test(arguments: ["play", "pause", "reroute"])
    func ignoresAnOldDeadlineFollowingPlaybackActivity(_ action: String) throws {
        let rig = ReplyIdleRig()
        try rig.play()
        rig.graph.drain()
        rig.clock.advance(.seconds(2))
        switch action {
        case "play": try rig.play()
        case "pause":
            try rig.play()
            rig.player.pause()
        default: rig.player.route(through: AVAudioEngine())
        }
        rig.clock.advance(.seconds(1))
        #expect(rig.graph.idleStops == 0)
        if action == "play" {
            rig.graph.drain()
            rig.clock.advance(.milliseconds(2_500))
            #expect(rig.graph.idleStops == 1)
        }
    }

    @Test func pausingADrainedReplyKeepsTheIdleDeadline() throws {
        let rig = ReplyIdleRig()
        try rig.play()
        rig.graph.drain()

        rig.clock.advance(.seconds(2))
        rig.player.pause()
        rig.clock.advance(.milliseconds(499))
        #expect(rig.graph.idleStops == 0)
        rig.clock.advance(.milliseconds(1))
        #expect(rig.graph.idleStops == 1)
    }

    @Test func replyPlayerNeverDeactivatesTheSharedSession() throws {
        // Check the iOS-only effect without activating a process-wide session or relying on recorder claims.
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let player = tests.deletingLastPathComponent()
            .appendingPathComponent("Sources/HailCore/Replies/PCM16AudioPlayer.swift")
        let source = try String(contentsOf: player, encoding: .utf8)
        #expect(!source.contains("setActive(false"))
    }

    @Test func redundantDetachKeepsTheStandaloneIdleDeadline() throws {
        let rig = ReplyIdleRig()
        rig.player.route(through: AVAudioEngine())
        rig.player.route(through: nil)
        try rig.play()
        rig.graph.drain()

        rig.clock.advance(.seconds(2))
        rig.player.route(through: nil)
        rig.clock.advance(.milliseconds(499))
        #expect(rig.graph.idleStops == 0)
        rig.clock.advance(.milliseconds(1))
        #expect(rig.graph.idleStops == 1)
    }

    @Test func queuedReplyInTheGuardedControllerHoldsAnIdlePlayer() throws {
        let rig = ReplyIdleRig()
        let guarder = AmbientReplyEchoGuard()
        let controller = ReplyPlaybackController(player: guarder.guarding(rig.player))
        try rig.play()
        rig.graph.drain()
        controller.queue = [ReplyStreamKey(endpointID: "fixture", replyID: UUID())]
        rig.clock.advance(.seconds(3))
        #expect(rig.graph.idleStops == 0)
        controller.queue.removeAll()
        rig.clock.advance(.seconds(3))
        #expect(rig.graph.idleStops == 1)
    }
}

@MainActor
private final class ReplyIdleRig {
    let clock = ReplyIdleClock()
    let graph = IdlePlaybackGraph()
    var activations = 0
    lazy var player = PCM16AudioPlayer(
        retiring: graph, idleStop: .init(grace: .milliseconds(2_500), schedule: clock.schedule),
        activate: { [weak self] in self?.activations += 1 }
    )

    func play(firstSample: UInt16 = 4_096) throws {
        let pcm = Data([UInt8(truncatingIfNeeded: firstSample), UInt8(firstSample >> 8), 0, 0])
        try player.schedule(
            AudioPayload(codec: .pcm16, sampleRate: 24_000, channels: 1, sequence: 0, isFinal: true, bytes: pcm),
            onPlayed: nil
        )
    }
}

@MainActor
private final class ReplyIdleClock {
    private var now: Duration = .zero
    private var deadlines: [(at: Duration, fire: @MainActor () -> Void)] = []

    func schedule(_ delay: Duration, _ fire: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        deadlines.append((now + delay, fire))
        // Deliver even a cancelled callback to exercise the player's stale-deadline protection.
        return {}
    }

    func advance(_ duration: Duration) {
        now += duration
        let ready = deadlines.filter { $0.at <= now }
        deadlines.removeAll { $0.at <= now }
        for deadline in ready { deadline.fire() }
    }
}

private final class IdlePlaybackGraph: ReplyAudioRenderingResource, PCM16PlaybackGraph {
    @MainActor var isStandalone: Bool { captureEngine == nil }
    @MainActor private var captureEngine: AVAudioEngine?
    @MainActor var isRunning = false
    @MainActor var isPlaying = false
    @MainActor var volume: Float = 1
    @MainActor var starts = 0
    @MainActor var idleStops = 0
    @MainActor private var pending: [(Float, @MainActor @Sendable () -> Void)] = []
    @MainActor private(set) var renderedFirstSamples: [Float] = []

    @MainActor func start() { isRunning = true; starts += 1 }
    @MainActor func stopIdle() {
        isRunning = false
        clearNode(reset: false)
        idleStops += 1
    }
    @MainActor func play() { isPlaying = isRunning }
    @MainActor func pause() { isPlaying = false }
    @MainActor func clearNode(reset: Bool) { isPlaying = false; pending.removeAll() }
    @MainActor func hasEngine(_ capture: AVAudioEngine?) -> Bool { captureEngine === capture }
    @MainActor func route(through capture: AVAudioEngine?, format: AVAudioFormat) {
        captureEngine = capture
    }

    @MainActor func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @MainActor @Sendable () -> Void) {
        guard isRunning, let first = buffer.floatChannelData?.pointee.pointee else { return }
        pending.append((first, played))
    }

    @MainActor func drain() {
        guard isPlaying, isRunning else { return }
        while !pending.isEmpty {
            let (sample, played) = pending.removeFirst()
            renderedFirstSamples.append(sample)
            played()
        }
    }
}
