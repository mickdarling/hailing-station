#if os(macOS)
import AVFAudio
import Testing
@testable import HailCore

extension PathBTests.AmbientWiringPathBFraming {
    @Test func healthyShortCallbacksFitInsideTheHold() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)

        for batch in 0..<3 {
            let first = 2 + batch * 10
            await fixture.wire.pause(on: first)
            do {
                try await feedCaughtUpCallbacks(fixture, probe: probe)
            } catch {
                await fixture.wire.release()
                throw error
            }
            await fixture.wire.release()
            try await fixture.waitForEncode(first + 9)
        }
        #expect(probe.resets == 0 && fixture.factoryCalls == 1)
        #expect(probe.submissions >= 29)
        #expect(await streamer.droppedCaptureBufferCount == 0)
        await streamer.stop()
        let packets = await fixture.wire.payloads
        try #require(packets.count == 4)
        #expect(packets.dropFirst().allSatisfy { $0.pathBSamples[800] > 7_000 })
    }

    private func feedCaughtUpCallbacks(_ fixture: PathBFixture, probe: PathBProbe) async throws {
        // Native timestamps advance by 10 ms. A scheduler delay between callbacks should not
        // turn the next batch into a burst or reuse a publication for an earlier range.
        for _ in 0..<10 {
            let midpoint = Int64((fixture.sentMic - 4_800 + 240) / 3)
            try fixture.render(through: fixture.sentMic + 1_440)
            try fixture.mic(480)
            try await PathBFixture.wait { probe.preparedThrough > midpoint }
        }
    }

    @Test func backlogOverflowRetiresTheReadyHeadBeforeEncoding() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)
        try await fixture.feedAfterReady(2, probe: probe)
        await fixture.wire.pause(on: 3)
        do {
            try fixture.render(through: fixture.sentMic + 5_760)
            try fixture.mic()
            try await PathBFixture.wait { probe.preparedThrough > 2_400 }
            try await PathBFixture.wait { await fixture.wire.entered >= 3 }

            // Fill the capture backlog only after the ready head is parked at the encoder.
            // Keep the render ring caught up so a separate reference fault cannot mask it.
            for index in 0..<11 {
                try fixture.render(through: fixture.sentMic + 5_760)
                try fixture.mic()
                if index < 9 {
                    let midpoint = Int64((fixture.sentMic - 7_200) / 3)
                    try await PathBFixture.wait { probe.preparedThrough > midpoint }
                }
            }
            try await PathBFixture.wait { await streamer.droppedCaptureBufferCount > 0 }
        } catch {
            await fixture.wire.release()
            throw error
        }
        await fixture.wire.release()
        try await fixture.waitForEncode(5)
        await streamer.stop()
        let packets = await fixture.wire.payloads
        try #require(packets.count >= 4)
        #expect(packets[1].pathBSamples[800] > 7_000)
        #expect(packets.dropFirst(2).allSatisfy { abs(Int($0.pathBSamples[800])) <= 1 })
    }

    @Test func retiringUnevenSpanKeepsBothSharedNeighborsAt4097() throws {
        let fixture = PathBFixture()
        let prepared = AmbientEchoReferenceCapture.LiveRender.Prepared(storage: .live)
        let render = try #require(AmbientEchoReferenceCapture.LiveRender.make(
            engine: fixture.engine, native: fixture.nativeTap, prepared: prepared
        ))
        defer { render.close() }
        let route = MacAmbientEchoRoute(observers: [], qualify: { .roomSpeaker })
        let qualification = try #require(route.takeSpeakerQualification())
        let proof = AmbientFrameEchoCapture.TimingProof(
            route: qualification, replyEngine: ObjectIdentifier(fixture.engine),
            mixerToPlayoutNanoseconds: 0, uncertaintyNanoseconds: 0
        )
        let clock = AmbientFrameEchoCapture.Clock(ticks: { PathBFixture.hostOrigin }, nanoseconds: { $0 })
        let timeline = AmbientFrameEchoCapture.LiveTimeline(proof: proof, boundary: render.beginProof(clock: clock),
                                                            makeCanceller: { PathBProbe() })
        try fixture.render(through: 5_760)
        try timeline.read(render, clock: clock)
        let first = try nativeSpan(0..<4_097, in: timeline, clock: clock)
        let next = try nativeSpan(4_097..<4_800, in: timeline, clock: clock)
        try timeline.submit(dueThrough: nil)

        #expect(first.normalized.clamped(to: next.normalized) == 1_365..<1_367)
        let before = try #require(timeline.reader(for: next)?())
        #expect(before.first == 9_000)
        try timeline.retire(first)
        let after = try #require(timeline.reader(for: next)?())
        #expect(after == before)
    }

    private func nativeSpan(_ bounds: Range<Int>, in timeline: AmbientFrameEchoCapture.LiveTimeline,
                            clock: AmbientFrameEchoCapture.Clock) throws -> AmbientFrameEchoCapture.LiveSpan {
        let pcm = try PathBFixture.buffer(bounds.count) { _ in 2_000 }
        return try #require(try timeline.addCapture(pcm, timing: .init(PathBFixture.stamp(bounds.lowerBound)),
                                                    clock: clock))
    }
}
#endif
