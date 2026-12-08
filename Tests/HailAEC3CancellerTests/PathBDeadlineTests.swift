#if os(macOS)
import AVFAudio
import Dispatch
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

extension PathBTests.Deadline {
    @Test func aBlockedRenderDrainCannotDelayTheEncoderOrWire() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let drain = DrainGate()
        fixture.storage.duringDrainCopy = drain.waitIfArmed
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        try await fixture.feedAfterReady(2, probe: probe)

        let mic = try #require(fixture.micTap)
        let render = try #require(fixture.renderTap)
        let wire = fixture.wire
        let renderStart = fixture.rendered
        drain.armed.store(true, ordering: .releasing)
        try await verifyOutputWhileBlocked(mic: mic, render: render, wire: wire, start: renderStart, drain: drain)

        fixture.sentMic += 3 * 4_800
        fixture.rendered += 3 * 4_800
        await wire.pause(on: 6)
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        // The first callback warms up the timeline. This position is inside the sixth callback.
        try await fixture.encodeAfterReady(6) { probe.submittedThrough > 6_400 }
        await streamer.stop()
        let packets = await wire.payloads
        try #require(packets.count == 6)
        #expect(packets.map(\.sequence) == Array(0..<6))
        #expect(packets.allSatisfy { $0.bytes.count == 3_200 })
        #expect(packets[5].pathBSamples[800] > 7_000)
    }

    private nonisolated func verifyOutputWhileBlocked(
        mic: @escaping AudioEngineOperations.Tap, render: @escaping AudioEngineOperations.Tap,
        wire: PathBWire, start renderStart: Int, drain: DrainGate
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { drain.release.signal() }
                let pcm = try PathBFixture.buffer(4_800) { _ in 2_000 }
                for turn in 3...5 {
                    let start = ContinuousClock.now
                    let deadline = start.advanced(by: .milliseconds(275))
                    render(pcm, PathBFixture.stamp(renderStart + (turn - 3) * 4_800))
                    mic(pcm, PathBFixture.stamp((turn - 1) * 4_800))
                    try await PathBFixture.wait(until: deadline) {
                        let encoded = await wire.encodeCount
                        let sent = await wire.payloads.count
                        return encoded >= turn && sent >= turn - 2
                    }
                    let encodedAt = await wire.encodeTimes[turn - 1]
                    let sentAt = await wire.sendTimes[turn - 3]
                    #expect(encodedAt <= deadline && sentAt <= deadline)
                    let remainedBlocked = drain.entered.load(ordering: .acquiring)
                    #expect(remainedBlocked)
                }
                let packets = await wire.payloads
                try #require(packets.count >= 3)
                #expect(packets.map(\.sequence) == Array(0..<packets.count))
                #expect(packets.allSatisfy { $0.bytes.count == 3_200 })
                #expect(packets[1].pathBSamples[800] > 7_000)
                #expect(abs(Int(packets[2].pathBSamples[800])) <= 1)
            }
            try await group.waitForAll()
        }
    }

    private final class DrainGate: Sendable {
        let armed = Atomic(false)
        let entered = Atomic(false)
        let release = DispatchSemaphore(value: 0)

        func waitIfArmed() {
            guard armed.exchange(false, ordering: .acquiring) else { return }
            entered.store(true, ordering: .releasing)
            release.wait()
        }
    }

    @Test func liveRenewalRetiresTheActiveReplyBeforeTheNewEncoder() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        streamer.recovery = { _ in true }
        await fixture.wire.fail(on: 2)
        try streamer.start()
        let original = try #require(streamer.streamID)
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        try await fixture.feedAfterReady(2, probe: probe)
        for turn in 3...5 { try await feed(fixture, turn: turn) }
        try await PathBFixture.wait { await fixture.wire.failed }
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        try await PathBFixture.wait { @MainActor in streamer.streamID != original }
        let resumed = try #require(streamer.streamID)
        try await feed(fixture, turn: 6)
        try await feed(fixture, turn: 7)
        fixture.nextReply()
        try await feed(fixture, turn: 8)
        try await fixture.feedAfterReady(9, probe: probe)
        await streamer.stop()

        let packets = await fixture.wire.payloads
        let first = packets.filter { $0.streamID == original }
        let next = packets.filter { $0.streamID == resumed }
        try #require(first.count == 2 && next.count == 4)
        #expect(first[1].pathBSamples[800] > 7_000)
        #expect(next.map(\.sequence) == Array(0..<4))
        #expect(next.allSatisfy { $0.bytes.count == 3_200 })
        #expect(next.map(\.isResume) == [true, false, false, false])
        #expect(next.map(\.isFinal) == [false, false, false, true])
        #expect(next.prefix(2).allSatisfy { abs(Int($0.pathBSamples[800])) <= 1 })
        #expect(next[3].pathBSamples[800] > 7_000)
        #expect(probe.resets >= 1 && fixture.factoryCalls == 2)
    }

    private func feed(_ fixture: PathBFixture, turn: Int) async throws {
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        try await fixture.waitForEncode(turn)
    }
}
#endif
