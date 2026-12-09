#if os(macOS)
import AVFAudio
import Foundation
import Testing
@testable import HailCore

extension PathBTests.AmbientWiringPathBGuard {
    @Test(arguments: PathBFixture.Preflight.allCases.filter { $0 != .qualified })
    func nativePreflightVetoesUnsafeGraphs(_ preflight: PathBFixture.Preflight) async throws {
        let fixture = PathBFixture()
        fixture.preflight = preflight
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await input(fixture, turn: 1)
        try await input(fixture, turn: 2)
        fixture.beginTail()
        try await input(fixture, turn: 3)
        fixture.endTail()
        try await input(fixture, turn: 4)
        await streamer.stop()
        let pcm = await fixture.wire.payloads.flatMap(\.pathBSamples)
        #expect(fixture.installs == 0 && fixture.factoryCalls == 0)
        #expect([0, 1, 2].allSatisfy { nearZero(pcm, packet: $0) })
        #expect(pcm[5_600] == 2_000)
    }

    @Test func nativePreflightOwnsBusUntilRemoval() throws {
        let fixture = PathBFixture()
        let tap: AudioEngineOperations.Tap = { _, _ in }
        let first = try AmbientEchoReferenceCapture.LiveRender.install(fixture.engine, tap: tap,
                                                                       native: fixture.nativeTap)
        defer { first?() }
        try #require(first != nil)
        let duplicate = try AmbientEchoReferenceCapture.LiveRender.install(fixture.engine, tap: tap,
                                                                           native: fixture.nativeTap)
        defer { duplicate?() }
        #expect(duplicate == nil && fixture.installs == 1)
        first?()
        let later = try AmbientEchoReferenceCapture.LiveRender.install(fixture.engine, tap: tap,
                                                                       native: fixture.nativeTap)
        try #require(later != nil)
        later?()
        #expect(fixture.installs == 2 && fixture.removals == 2)
    }

    @Test(arguments: [PathBFixture.Setup.unavailable, .throwsError])
    func failedRenderSetupRetriesOnTheNextReply(_ failure: PathBFixture.Setup) async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        fixture.setup = failure
        fixture.observeFirstSelection = true
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await input(fixture, turn: 1)
        // A completed encode can be a hold expiry. Wait for the producer to reject
        // this selection before making the graph eligible for the later reply.
        try await PathBFixture.wait { await fixture.wire.firstSelection?.holds == false }
        try await input(fixture, turn: 2)
        let failedInstalls = failure == .throwsError ? 1 : 0
        #expect(fixture.installs == failedInstalls && fixture.renderTap == nil)

        fixture.setup = .install
        try await input(fixture, turn: 3)
        fixture.beginTail()
        try await input(fixture, turn: 4)
        #expect(fixture.installs == failedInstalls && fixture.factoryCalls == 0)

        fixture.endTail()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 5)
        try #require(fixture.renderTap != nil && fixture.installs == failedInstalls + 1)
        try await fixture.feedAfterReady(6, probe: probe)
        await streamer.stop()
        let packets = await fixture.wire.payloads
        try #require(packets.count == 6)
        #expect(packets.prefix(4).allSatisfy { $0.bytes == Data(count: 3_200) })
        #expect(packets[5].pathBSamples[800] > 7_000)
        #expect(fixture.factoryCalls == 1 && fixture.player.restarts == 0)
    }

    @Test func stalledEngineRestartMasksQueuedPCMAndRequalifiesTheSameStream() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        let stream = streamer.streamID
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)
        for turn in 2...4 { try await fixture.feedAfterReady(turn, probe: probe) }
        try await PathBFixture.wait { await fixture.wire.payloads.count >= 2 }
        #expect(await fixture.wire.payloads[1].pathBSamples[800] > 7_000)

        try await restartWithReadyBuffer(fixture, probe: probe, turn: 5)
        fixture.beginTail()
        try await input(fixture, turn: 6)

        fixture.endTail()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 7)
        try await fixture.feedAfterReady(8, probe: probe)
        await streamer.stop()
        let packets = await fixture.wire.payloads
        try #require(packets.count == 8)
        #expect(packets.allSatisfy { $0.streamID == stream })
        #expect(packets.map(\.sequence) == Array(0..<8))
        let samples = packets.flatMap(\.pathBSamples)
        #expect([4, 5].allSatisfy { nearZero(samples, packet: $0) })
        #expect(packets[7].pathBSamples[800] > 7_000)
        #expect(fixture.installs == 2 && fixture.removals == 2 && fixture.factoryCalls == 2)
    }

    private func restartWithReadyBuffer(_ fixture: PathBFixture, probe: PathBProbe, turn: Int) async throws {
        let prepared = probe.preparations
        await fixture.wire.pause(on: turn)
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        do {
            try await PathBFixture.wait { await fixture.wire.entered == turn && probe.preparations > prepared }
            try await PathBFixture.wait(until: .now.advanced(by: .seconds(12))) { @MainActor in
                fixture.player.restarts == 1
            }
        } catch {
            await fixture.wire.release()
            throw error
        }
        #expect(fixture.running && fixture.removals == 1)
        await fixture.wire.release()
        try await fixture.waitForEncode(turn)
    }

    @Test func disablingAECRemovesTheActiveTapAndResetsTheWorker() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)
        for turn in 2...4 { try await fixture.feedAfterReady(turn, probe: probe) }
        try await PathBFixture.wait { await fixture.wire.payloads.count >= 2 }
        #expect(await fixture.wire.payloads[1].pathBSamples[800] > 7_000)

        fixture.preference.setEnabled(false)
        try await input(fixture, turn: 5)
        try await PathBFixture.wait { probe.resets > 0 }
        #expect(probe.resets == 1 && fixture.removals == 1 && fixture.renderTap == nil)
        #expect(fixture.running && fixture.micTap != nil)
        try await input(fixture, turn: 6)
        await streamer.stop()
        let samples = await fixture.wire.payloads.flatMap(\.pathBSamples)
        #expect(nearZero(samples, packet: 4) && nearZero(samples, packet: 5))
        #expect(fixture.removals == 1)
    }

    @Test func admissionVetoRetiresAnActiveReplyWithReadyPCM() async throws {
        let probe = PathBProbe()
        probe.value = { (4_800..<6_400).contains($0) ? 12_000 : 9_000 }
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)
        for turn in 2...4 { try await fixture.feedAfterReady(turn, probe: probe) }
        try await PathBFixture.wait { await fixture.wire.payloads.count >= 2 }
        #expect(await fixture.wire.payloads[1].pathBSamples[800] > 7_000)
        await fixture.wire.pause(on: 5)
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic(sample: { _ in 12_000 })
        try await PathBFixture.wait { await fixture.wire.entered == 5 && probe.preparedThrough > 4_800 }
        let submitted = probe.submissions
        try #require(submitted >= 30 && probe.resets == 0)
        streamer.suspendTransport()
        await fixture.wire.release()
        await fixture.wire.pause(on: 6)
        streamer.resumeTransport()
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        try await PathBFixture.wait { await fixture.wire.entered == 6 }
        try await PathBFixture.wait { @MainActor in probe.resets > 0 || probe.submissions > submitted }
        #expect(probe.resets == 1 && fixture.factoryCalls == 1)
        #expect(await fixture.wire.encodeCount == 4)
        await fixture.wire.release()
        await streamer.stop()
        let packets = await fixture.wire.payloads
        #expect(packets.allSatisfy { !$0.pathBSamples.contains(12_000) })
    }
}
#endif
