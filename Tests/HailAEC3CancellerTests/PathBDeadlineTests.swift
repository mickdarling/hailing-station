#if os(macOS)
import AVFAudio
import Dispatch
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

extension PathBTests.AmbientWiringPathBDeadline {
    @Test func aBlockedRenderDrainCannotDelayTheEncoderOrWire() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let drain = DrainGate()
        fixture.storage.duringDrainCopy = drain.waitIfArmed
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)
        let wire = fixture.wire
        defer { drain.release.signal() }
        await wire.pause(on: 2)
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        try await PathBFixture.wait { probe.preparedThrough > 800 }

        // Refreshes of the parked selection can drain render before the measured mic callbacks.
        drain.armed.store(true, ordering: .releasing)
        try fixture.render(through: fixture.rendered + 480)
        let mic = try #require(fixture.micTap)
        let render = try #require(fixture.renderTap)
        try await verifyOutputWhileBlocked(mic: mic, render: render, wire: wire,
                                           start: fixture.rendered, drain: drain)

        // Let the producer drain and submit the backlog before delivering the recovery callback.
        try await PathBFixture.wait { probe.submittedThrough > 5_600 }
        fixture.sentMic += 3 * 4_800
        fixture.rendered += 3 * 4_800
        await wire.pause(on: 6)
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        // The first callback warms up the timeline. This position is inside the sixth callback.
        try await fixture.encodeAfterReady(6) { probe.preparedThrough > 6_400 }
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
                try await PathBFixture.wait { drain.entered.load(ordering: .acquiring) }
                await wire.release()
                try await PathBFixture.wait { await wire.encodeCount == 2 }
                let pcm = try PathBFixture.buffer(4_800) { _ in 2_000 }
                for turn in 3...5 {
                    render(pcm, PathBFixture.stamp(renderStart + (turn - 3) * 4_800))
                    let time = PathBFixture.stamp((turn - 1) * 4_800)
                    let deadline = ContinuousClock.now.advanced(by: .milliseconds(275))
                    mic(pcm, time)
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
        try await fixture.warmUpReply(encoding: 1)
        try await fixture.feedAfterReady(2, probe: probe)
        for turn in 3...5 { try await fixture.feedAfterReady(turn, probe: probe) }
        try await PathBFixture.wait {
            let failed = await fixture.wire.failed
            let observed = await streamer.failure != nil
            return failed && observed
        }
        try await queueReadyRenewal(fixture, probe: probe)
        try await PathBFixture.wait { @MainActor in streamer.streamID != original }
        let resumed = try #require(streamer.streamID)
        try await fixture.waitForEncode(6)
        try await feed(fixture, turn: 7)
        fixture.nextReply()
        try await fixture.warmUpReply(encoding: 8)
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

    private func queueReadyRenewal(_ fixture: PathBFixture, probe: PathBProbe) async throws {
        // The recovery turn and its successor both have ready output from the old reply.
        await fixture.wire.pause(on: 6)
        do {
            for midpoint in [Int64(7_200), 8_800] {
                try fixture.render(through: fixture.sentMic + 5_760)
                try fixture.mic()
                try await PathBFixture.wait { probe.preparedThrough > midpoint }
            }
        } catch {
            await fixture.wire.release()
            throw error
        }
        await fixture.wire.release()
    }

    private func feed(_ fixture: PathBFixture, turn: Int) async throws {
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        try await fixture.waitForEncode(turn)
    }
}
#endif
