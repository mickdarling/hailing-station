// swiftlint:disable file_length
import AVFAudio
import Dispatch
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

@MainActor
@Suite struct AmbientEchoReferenceCaptureTests {
    @Test func defaultAndExplicitNilKeepTheProductionReplyTailByteIdentical() throws {
        let baseline = try captureThroughReplyTail(explicitNil: false)
        let disabled = try captureThroughReplyTail(explicitNil: true)
        let original = EchoTapFixture.bytes(try EchoTapFixture.buffer(frames: 3))
        let silence = [UInt8](repeating: 0, count: original.count)
        #expect(baseline == [original, silence, silence, original])
        #expect(disabled == baseline)
    }

    @Test func injectedSinkReceivesTwoNativeSpansFromTheSameInstallation() throws {
        let fixture = EchoTapFixture()
        let guarder = AmbientReplyEchoGuard()
        var feeds: [AmbientEchoReferenceFeed] = []
        var route: MacAmbientEchoRoute?
        let capture = try guarder.ambientCapture(mode: .plain, referenceSink: { feed, qualified in
            feeds.append(feed)
            route = qualified
        }, referenceOperations: fixture.referenceOperations)
        let stream = try capture.start()
        defer {
            capture.stop()
            withExtendedLifetime(stream) {}
        }
        let feed = try #require(feeds.first)
        let taps = try #require(fixture.referenceTaps)
        let mic = try EchoTapFixture.buffer(frames: 3)
        let render = try EchoTapFixture.buffer(frames: 7, rate: 44_100, channels: 2)
        taps.microphone(mic, AVAudioTime(hostTime: 9, sampleTime: -2, atRate: 48_000))
        taps.render(render, AVAudioTime(hostTime: 31, sampleTime: 144, atRate: 44_100))
        taps.microphone(mic, AVAudioTime(sampleTime: 72, atRate: 48_000))

        let microphones = blocks(feed, .microphone)
        let renders = blocks(feed, .render)
        #expect(microphones.map(\.frameCount) == [3, 3])
        #expect(microphones.map(\.timing.sampleTime) == [-2, 72])
        #expect(microphones.map(\.timing.hostTime) == [9, nil])
        #expect(microphones.allSatisfy { $0.pcm == [EchoTapFixture.bytes(mic)] })
        let rendered = try #require(renders.first)
        #expect(renders.count == 1)
        #expect(rendered.frameCount == 7)
        #expect(rendered.timing.hostTime == 31 && rendered.timing.sampleTime == 144)
        #expect(rendered.timing.sampleRate == 44_100)
        #expect(rendered.format.mSampleRate == 44_100 && rendered.format.mChannelsPerFrame == 2)
        #expect(rendered.pcm == EchoTapFixture.planes(render))
        #expect(fixture.legacyTapCount == 1)
        #expect(fixture.installations == 1 && fixture.feedsMade == 1)
        #expect(route?.output == .roomSpeaker)
        capture.stop()
        #expect(fixture.removals == 1 && route?.output == .unknown)
        taps.render(render, AVAudioTime(hostTime: 32))
        #expect(blocks(feed, .render).isEmpty)
    }

    @Test func aNewInstallationHasANewGenerationAndRejectsOldCallbacks() throws {
        let fixture = EchoTapFixture()
        var feeds: [AmbientEchoReferenceFeed] = []
        let capture = try AmbientReplyEchoGuard().ambientCapture(mode: .plain, referenceSink: { feed, _ in
            feeds.append(feed)
        }, referenceOperations: fixture.referenceOperations)
        let original = try capture.start()
        defer { withExtendedLifetime(original) {} }
        let first = try #require(feeds.first)
        let taps = try #require(fixture.referenceTaps)
        capture.stop()

        let restarted = try capture.start()
        defer {
            capture.stop()
            withExtendedLifetime(restarted) {}
        }
        let fresh = try #require(feeds.last)
        #expect(fresh.generation != first.generation)
        #expect(fixture.installations == 2 && fixture.legacyTapCount == 2)
        taps.microphone(try EchoTapFixture.buffer(frames: 3), AVAudioTime(hostTime: 33))
        #expect(blocks(fresh, .microphone).isEmpty)
    }

    @Test func failedEngineStartRemovesBothReferenceTapsWithoutPublishingAFeed() throws {
        let fixture = EchoTapFixture()
        fixture.failStart = true
        let capture = try AmbientReplyEchoGuard().ambientCapture(mode: .plain, referenceSink: { _, _ in
            Issue.record("A failed engine start published a feed")
        }, referenceOperations: fixture.referenceOperations)
        #expect(throws: EchoTapFixture.StartError.self) { _ = try capture.start() }
        #expect(fixture.installations == 1 && fixture.removals == 1 && fixture.qualifications == 0)
    }

    private func blocks(_ feed: AmbientEchoReferenceFeed, _ source: AmbientEchoReferenceFeed.Source)
        -> [AmbientEchoTapRing.Block] {
        var blocks: [AmbientEchoTapRing.Block] = []
        feed.drain(source) { event in
            switch event {
            case .block(let block): blocks.append(block)
            case .gap: Issue.record("Unexpected gap in synthetic input")
            }
        }
        return blocks
    }

    private func captureThroughReplyTail(explicitNil: Bool) throws -> [[UInt8]] {
        let fixture = EchoTapFixture()
        let clock = EchoGuardClock()
        let reports = Atomic(0)
        let guarder = AmbientReplyEchoGuard(now: { clock.now }, reportTask: { work in
            reports.wrappingAdd(1, ordering: .relaxed)
            return Task { @MainActor in await work() }
        })
        let player = guarder.guarding(DuplexPlayer())
        let capture = try fixture.disabledCapture(guarder, explicitNil: explicitNil)
        let preReply = try EchoTapFixture.buffer(frames: 3)
        let stream = try capture.start()
        defer { capture.stop() }
        let receiver = EchoTapReceiver(stream)
        let tap = try #require(fixture.legacyTap)
        let time = AVAudioTime(hostTime: 1, sampleTime: 0, atRate: 48_000)

        var output = [try receiver.forward(preReply, at: time, via: tap)]
        let reply = AudioPayload(codec: .pcm16, sampleRate: 24_000, channels: 1, sequence: 0,
                                 streamID: UUID(), isFinal: true, bytes: Data([1, 0]))
        try player.schedule(reply, onPlayed: nil)
        #expect(guarder.isMasking)
        output.append(try receiver.forward(preReply, at: time, via: tap))
        guarder.setReplyAudible(false)
        clock.advance(by: .milliseconds(399))
        #expect(guarder.isMasking)
        output.append(try receiver.forward(preReply, at: time, via: tap))
        clock.advance(by: .milliseconds(1))
        #expect(!guarder.isMasking)
        output.append(try receiver.forward(preReply, at: time, via: tap))
        #expect(fixture.legacyTapCount == 1 && reports.load(ordering: .relaxed) == 1)
        #expect(fixture.feedsMade == 0 && fixture.installations == 0 && fixture.qualifications == 0)
        #expect(fixture.scheduledRetirements == 0)
        return output
    }
}

extension AmbientEchoReferenceCaptureTests {
    @Test func ownedPCMInitializerPreservesDeliveryAndTakesTheOriginalBuffer() throws {
        let fixture = try FrameFixture()
        let pair = try fixture.ready()
        let pcm = try EchoTapFixture.buffer(frames: 160, rate: 16_000)
        let now = ContinuousClock.now
        let buffer = AudioCaptureBuffer(
            ownedPCM: pcm, admissionEpoch: fixture.admission.epoch, capturedAt: now, delivery: pair.delivery
        )
        #expect(buffer.pcmBuffer === pcm && buffer.capturedAt == now)
        #expect(buffer.delivery?.startSample == pair.release().frame.startSample)
        fixture.admission.setPaused(true)
        #expect(buffer.delivery?.allowsPCM == false)
    }

    @Test func optInUsesOnlyTheRingInputAndRetiresItOnCaptureStop() throws {
        let fixture = EchoTapFixture()
        let probe = FrameProbe()
        let clock = VirtualFrameClock()
        var installed: AmbientEchoReferenceFeed?
        var operations = fixture.referenceOperations
        let makeFeed = operations.makeFeed
        operations.makeFeed = {
            let feed = makeFeed()
            installed = feed
            return feed
        }
        let capture = AmbientEchoReferenceCapture.make(
            engine: AVAudioEngine(), sink: { _, _ in Issue.record("The frame feed reached the S3a sink") },
            operations: operations,
            frames: .init(makeCanceller: { FrameProbe.Canceller(probe, latency: 0, warmup: 0) },
                          timing: { engine, route in .init(
                              route: route, replyEngine: ObjectIdentifier(engine), mixerToPlayoutNanoseconds: 0,
                              uncertaintyNanoseconds: 0
                          ) }, receive: probe.receive, clock: clock.input, automaticTicks: false)
        )
        let stream = try capture.start()
        defer { capture.stop(); withExtendedLifetime(stream) {} }
        let feed = try #require(installed)
        let taps = try #require(fixture.referenceTaps)
        #expect(fixture.legacyTapCount == 0 && fixture.installations == 1)
        #expect(capture.inputEngineState == .running)
        let pcm = try EchoTapFixture.buffer(frames: 3)
        taps.microphone(pcm, AVAudioTime(hostTime: ClockOrigin.at(0), sampleTime: 0, atRate: 48_000))
        #expect(feed.ingress.delivered?.count == 1)
        #expect(feed.publication(.microphone).cursor > 0)
        capture.stop()
        #expect(feed.isRetired && capture.inputEngineState == .stopped)
    }

    @Test func automaticFrameOwnerObservesTheGapAndPermanentlyRevokesTheHeldPair() async throws {
        let fixture = EchoTapFixture()
        let probe = FrameProbe()
        let clock = VirtualFrameClock()
        let anchored = DispatchSemaphore(value: 0)
        let received = DispatchSemaphore(value: 0)
        let feed = AmbientEchoReferenceFeed()
        var operations = fixture.referenceOperations
        operations.makeFeed = { feed }
        let input = AmbientFrameEchoCapture.Clock(ticks: clock.input.ticks, nanoseconds: { ticks in
            if ticks == ClockOrigin.at(0) { anchored.signal() }
            return ticks
        })
        let capture = makeAutomaticFrameCapture(operations: operations, clock: input, probe: probe) { pending in
            probe.receive(pending)
            received.signal()
        }
        let stream = try capture.start()
        defer { capture.stop(); withExtendedLifetime(stream) {} }
        try #require(await anchored.waitOnEchoTestThread())
        let taps = try #require(fixture.referenceTaps)
        try seedFrameTaps(taps)
        for tick in UInt64(25)...26 {
            clock.set(tick: tick)
            try #require(await received.waitOnEchoTestThread())
        }
        let held = try #require(probe.pending.last)
        try #require(held.delivery.allowsPCM && probe.captures.count == 1)
        #expect(held.release().frame.samples.contains { $0 != 0 })

        try injectRenderGapAndAttemptCompetingDrains(feed, tap: taps.render)
        #expect(!held.delivery.allowsPCM)

        for tick in UInt64(27)...28 {
            clock.set(tick: tick)
            try #require(await received.waitOnEchoTestThread())
            #expect(!held.delivery.allowsPCM)
            #expect(probe.pending.last?.release().frame.samples == Array(repeating: 0, count: 160))
        }
        #expect(held.release().frame.samples == Array(repeating: 0, count: 160))
        #expect(probe.captures.count == 1)
    }

    private func injectRenderGapAndAttemptCompetingDrains(
        _ feed: AmbientEchoReferenceFeed, tap: AudioEngineOperations.Tap
    ) throws {
        let oversized = try EchoTapFixture.buffer(frames: AmbientEchoTapRing.maximumFrames + 1)
        tap(oversized, AVAudioTime(hostTime: ClockOrigin.at(17), sampleTime: 8_192, atRate: 48_000))
        #expect(feed.publication(.render).faults == 1)
        #expect(feed.bindDrainer() == nil)
        #expect(feed.drain(.render) { _ in Issue.record("A legacy drain consumed frame-owner events") } == nil)
        #expect(feed.ring(.render).drain { _ in Issue.record("A producer borrow drained frame-owner events") } == nil)
    }

    private func makeAutomaticFrameCapture(
        operations: AmbientEchoReferenceCapture.Operations, clock: AmbientFrameEchoCapture.Clock, probe: FrameProbe,
        receive: @escaping @Sendable (AmbientFrameEchoCapture.Pending) -> Void
    ) -> AVAudioEngineCapture {
        AmbientEchoReferenceCapture.make(
            engine: AVAudioEngine(), sink: { _, _ in Issue.record("A competing sink received the frame feed") },
            operations: operations,
            frames: .init(makeCanceller: { FrameProbe.Canceller(probe, latency: 0, warmup: 0) },
                          timing: { engine, route in .init(
                              route: route, replyEngine: ObjectIdentifier(engine), mixerToPlayoutNanoseconds: 0,
                              uncertaintyNanoseconds: 0
                          ) }, receive: receive, clock: clock, automaticTicks: true)
        )
    }

    private func seedFrameTaps(_ taps: AmbientEchoReferenceCapture.Taps) throws {
        let pcm = try EchoTapFixture.buffer(frames: 4_096)
        for (position, elapsed) in [(Int64(0), UInt64(0)), (4_096, 85_333_333)] {
            let host = ClockOrigin.at(0) + elapsed
            taps.microphone(pcm, AVAudioTime(hostTime: host + 5_000_000, sampleTime: position, atRate: 48_000))
            taps.render(pcm, AVAudioTime(hostTime: host, sampleTime: position, atRate: 48_000))
        }
    }

    @Test func nilOwnerCopiesLegacyPCMAndMetadataThroughTheOriginalTap() async throws {
        let fixture = EchoTapFixture()
        let capture = try fixture.disabledCapture(AmbientReplyEchoGuard(), explicitNil: true)
        let admission = AudioCaptureAdmission()
        admission.setPaused(false)
        let stream = try AudioCaptureAdmission.$current.withValue(admission) { try capture.start() }
        defer { capture.stop() }
        let tap = try #require(fixture.legacyTap)
        let source = try EchoTapFixture.buffer(frames: 3, rate: 44_100, channels: 2)
        let original = try #require(AudioCaptureAdmission.copy(source, through: admission))
        let before = ContinuousClock.now
        tap(source, AVAudioTime(hostTime: 1, sampleTime: -3, atRate: 44_100))
        let after = ContinuousClock.now
        source.floatChannelData?[0][0] = 0
        capture.stop() // Close the stream so missing PCM fails the requirement immediately.
        var iterator = stream.makeAsyncIterator()
        let received = try #require(await iterator.next())
        #expect(EchoTapFixture.planes(received.pcmBuffer) == EchoTapFixture.planes(original.pcmBuffer))
        #expect(received.pcmBuffer.frameLength == original.pcmBuffer.frameLength)
        #expect(received.pcmBuffer.format == original.pcmBuffer.format)
        #expect(received.pcmBuffer !== source && received.admissionEpoch == original.admissionEpoch)
        #expect(received.delivery == nil && original.delivery == nil)
        #expect((before...after).contains(received.capturedAt))
        #expect(fixture.legacyTapCount == 1 && fixture.installations == 0 && fixture.feedsMade == 0)
    }

    @Test(arguments: [true, false])
    func carry8And9PrequalificationIngressAndSampleTimeCannotBePaired(earlyEntry: Bool) throws {
        let rejected = try qualificationProbe(earlyEntry: earlyEntry, qualified: false)
        #expect(rejected.pending.count == 2 && rejected.captures.isEmpty)
        #expect(rejected.references.isEmpty && rejected.pending.allSatisfy { !$0.delivery.allowsPCM })

        let control = try qualificationProbe(earlyEntry: earlyEntry, qualified: true)
        #expect(control.pending.count == 2)
        #expect(control.references.map(\.startSample) == [160] && control.captures.map(\.startSample) == [160])
    }

    private func qualificationProbe(earlyEntry: Bool, qualified: Bool) throws -> FrameProbe {
        let feed = AmbientEchoReferenceFeed()
        let clock = VirtualFrameClock()
        let admission = AudioCaptureAdmission()
        feed.ingress.admission = admission.enableEpochSnapshot()
        let mic = try AmbientEchoTapPort(feed.ring(.microphone))
        let render = try AmbientEchoTapPort(feed.ring(.render))
        let route = MacAmbientEchoRoute(observers: [], qualify: { .roomSpeaker })
        let token = try #require(route.takeSpeakerQualification())
        let pcm = try EchoTapFixture.buffer(frames: 4_096)
        let origin = ClockOrigin.at(0)
        let unqualifiedEntry = earlyEntry && !qualified
        let first = earlyEntry || qualified ? origin + 5_000_000 : origin - 5_000_000
        defer { mic.close(); render.close(); mic.retire(); render.retire() }

        if !unqualifiedEntry { _ = feed.qualify(at: clock.input) }
        mic.withStampedRing(beforeClaim: {
            if unqualifiedEntry { _ = feed.qualify(at: clock.input) }
        }, { ring, stamp in
            #expect(stamp?.route == (unqualifiedEntry ? 0 : 1))
            let time = AVAudioTime(hostTime: first, sampleTime: -4_096, atRate: 48_000)
            ring.submit(pcm, timing: .init(time), stamp: stamp)
        })
        push(pcm, through: mic, host: first + 85_333_333, position: 0)
        push(pcm, through: render, host: origin, position: -4_096)
        push(pcm, through: render, host: origin + 85_333_333, position: 0)
        let probe = FrameProbe()
        let owner = AmbientFrameEchoCapture(clock: clock.input, makeCanceller: {
            FrameProbe.Canceller(probe, latency: 0, warmup: 0)
        }, automaticTicks: false, receive: probe.receive)
        defer { feed.retire(); owner.stop() }
        let timing = AmbientFrameEchoCapture.TimingProof(
            route: token, replyEngine: ObjectIdentifier(feed), mixerToPlayoutNanoseconds: -20_000_000,
            uncertaintyNanoseconds: 0
        )
        owner.bind(.init(feed: feed, captureEngine: ObjectIdentifier(feed), route: token,
                             qualifiedAt: origin, timing: timing))
        try driveQualificationProbe(owner, clock: clock, probe: probe)
        return probe
    }

    private func driveQualificationProbe(
        _ owner: AmbientFrameEchoCapture, clock: VirtualFrameClock, probe: FrameProbe
    ) throws {
        owner.tickForTesting()
        owner.settleForTesting()
        try #require(probe.configureAttempts == 1)
        for tick in UInt64(25)...26 {
            clock.set(tick: tick)
            owner.tickForTesting()
            owner.settleForTesting()
        }
    }

    private func push(_ pcm: AVAudioPCMBuffer, through port: AmbientEchoTapPort, host: UInt64, position: Int64) {
        let time = AVAudioTime(hostTime: host, sampleTime: position, atRate: 48_000)
        port.withStampedRing { ring, stamp in ring.submit(pcm, timing: .init(time), stamp: stamp) }
    }
}

private final class EchoTapReceiver: Sendable {
    private let received = DispatchSemaphore(value: 0)
    private let bytes = Mutex([UInt8]())

    init(_ stream: AsyncStream<AudioCaptureBuffer>) {
        Task.detached {
            for await buffer in stream {
                let next = EchoTapFixture.bytes(buffer.pcmBuffer)
                self.bytes.withLock { $0 = next }
                self.received.signal()
            }
        }
    }

    func forward(_ pcm: AVAudioPCMBuffer, at time: AVAudioTime, via tap: AudioEngineOperations.Tap) throws -> [UInt8] {
        tap(pcm, time)
        try #require(received.wait(timeout: .now() + .seconds(3)) == .success)
        return bytes.withLock { $0 }
    }
}
