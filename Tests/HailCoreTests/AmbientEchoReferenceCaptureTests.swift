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
