import AVFAudio
import Dispatch
import Testing
@testable import HailCore

@MainActor
@Suite struct AmbientEchoTapPortTests {
    @Test func overlapIsOrderedAfterActivePCMAndBeforeLaterPCM() throws {
        let ring = AmbientEchoTapRing()
        let port = try AmbientEchoTapPort(ring)
        defer { port.close(); port.retire() }
        let buffer = try EchoTapFixture.buffer(frames: 3)

        port.withRing { active in
            active.submit(buffer, timing: .init(AVAudioTime(hostTime: 10)))
            port.withRing { _ in Issue.record("An overlapping callback acquired the tap") }
        }
        var seen = events(in: ring)
        port.withRing { $0.submit(buffer, timing: .init(AVAudioTime(hostTime: 30))) }
        seen += events(in: ring)
        #expect(seen == [.pcm(10), .gap(.overlappingCallback), .pcm(30)])
    }

    @Test func drainReportsOverlapWithoutAnotherCallback() throws {
        let ring = AmbientEchoTapRing()
        let port = try AmbientEchoTapPort(ring)
        defer { port.close(); port.retire() }
        let buffer = try EchoTapFixture.buffer(frames: 3)
        let owned = try #require(AudioCaptureBuffer(copying: buffer))
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        port.withRing { $0.submit(buffer, timing: .init(AVAudioTime(hostTime: 10))) }
        defer { resume.signal() }
        startEchoTapTestThread {
            defer { returned.signal() }
            port.withRing {
                entered.signal()
                #expect(resume.wait(timeout: .now() + .seconds(5)) == .success)
                $0.submit(owned.pcmBuffer, timing: .init(AVAudioTime(hostTime: 20)))
            }
        }
        try #require(entered.wait(timeout: .now() + .seconds(3)) == .success)
        port.withRing { _ in Issue.record("An overlapping callback acquired the tap") }
        #expect(events(in: ring) == [.pcm(10)])

        resume.signal()
        try #require(returned.wait(timeout: .now() + .seconds(3)) == .success)
        #expect(events(in: ring) == [.pcm(20), .gap(.overlappingCallback)])
        #expect(events(in: ring).isEmpty)
    }

    @Test func dropDuringReleaseStillAppearsAfterTheFirstGapWasDrained() throws {
        let ring = AmbientEchoTapRing()
        let port = try AmbientEchoTapPort(ring)
        defer { port.close(); port.retire() }
        let buffer = try EchoTapFixture.buffer(frames: 3)

        port.withRing(beforeRelease: {
            #expect(events(in: ring) == [.pcm(10), .gap(.overlappingCallback)])
            port.withRing { _ in Issue.record("A callback acquired the tap before release") }
        }, { active in
            active.submit(buffer, timing: .init(AVAudioTime(hostTime: 10)))
            port.withRing { _ in Issue.record("An overlapping callback acquired the tap") }
        })
        #expect(events(in: ring) == [.gap(.overlappingCallback)])
        #expect(events(in: ring).isEmpty)
    }

    @Test func acquisitionLosesOneCompareExchangeAndReportsTheDropBeforeLaterPCM() throws {
        let ring = AmbientEchoTapRing()
        let port = try AmbientEchoTapPort(ring)
        defer { port.close(); port.retire() }
        let buffer = try EchoTapFixture.buffer(frames: 3)

        port.withRing(beforeClaim: {
            port.withRing { $0.submit(buffer, timing: .init(AVAudioTime(hostTime: 10))) }
        }, { _ in
            Issue.record("Acquisition retried after losing the compare-exchange")
        })
        port.withRing { $0.submit(buffer, timing: .init(AVAudioTime(hostTime: 30))) }
        #expect(events(in: ring) == [.pcm(10), .gap(.overlappingCallback), .pcm(30)])
        #expect(events(in: ring).isEmpty)
    }

    @Test func overlapImmediatelyAfterClaimKeepsTheClaimedBlockBeforeTheGap() throws {
        let ring = AmbientEchoTapRing()
        let port = try AmbientEchoTapPort(ring)
        defer { port.close(); port.retire() }
        let buffer = try EchoTapFixture.buffer(frames: 3)

        port.withRing(afterClaim: {
            port.withRing { _ in Issue.record("An overlapping callback acquired the tap") }
            #expect(events(in: ring).isEmpty)
        }, {
            $0.submit(buffer, timing: .init(AVAudioTime(hostTime: 10)))
        })
        port.withRing { $0.submit(buffer, timing: .init(AVAudioTime(hostTime: 30))) }
        #expect(events(in: ring) == [.pcm(10), .gap(.overlappingCallback), .pcm(30)])
        #expect(events(in: ring).isEmpty)
    }

    @Test func failedClaimsPreserveTheActiveBitAndReleasePreservesTheDropCount() {
        let producer = AmbientEchoTapRing.Producer()
        producer.withClaim(beforeClaim: {
            producer.withClaim { drops in
                #expect(drops == 0)
                for _ in 0..<2 {
                    producer.withClaim { _ in Issue.record("A drop released the active claim") }
                }
            }
        }, { _ in
            Issue.record("A compare-exchange succeeded with a stale drop count")
        })
        producer.withClaim { drops in #expect(drops == 3) }
        #expect(producer.snapshot().trailingDrops == 3)
    }

    @Test func staleCallbackDoesNotMarkGapOnBusyReplacementTap() throws {
        let stale = try AmbientEchoTapPort(AmbientEchoTapRing())
        stale.close()
        stale.retire()

        let ring = AmbientEchoTapRing()
        let fresh = try AmbientEchoTapPort(ring)
        defer { fresh.close(); fresh.retire() }
        let buffer = try EchoTapFixture.buffer(frames: 3)
        fresh.withRing { active in
            stale.withRing { _ in Issue.record("A stale callback acquired the replacement tap") }
            active.submit(buffer, timing: .init(AVAudioTime(hostTime: 10)))
        }
        #expect(events(in: ring) == [.pcm(10)])
    }

    private enum Event: Equatable {
        case pcm(UInt64?)
        case gap(AmbientEchoTapRing.Gap)
    }

    private func events(in ring: AmbientEchoTapRing) -> [Event] {
        var events: [Event] = []
        ring.drain { event in
            switch event {
            case .block(let block): events.append(.pcm(block.timing.hostTime))
            case .gap(let gap): events.append(.gap(gap))
            }
        }
        return events
    }
}

extension AmbientEchoTapPortTests {
    @Test func carry10DrainClearingParkedGapCanDropAClaimWithoutOverlap() throws {
        let ring = AmbientEchoTapRing()
        let port = try AmbientEchoTapPort(ring)
        defer { port.close(); port.retire() }
        let oversized = try EchoTapFixture.buffer(frames: AmbientEchoTapRing.maximumFrames + 1)
        port.withRing { $0.submit(oversized, timing: .init(AVAudioTime(hostTime: 2))) }
        let fault = ring.publication.faults
        port.withStampedRing(beforeClaim: {
            #expect(events(in: ring) == [.gap(.unsupportedBuffer)])
        }, { _, _ in Issue.record("The drain changed the parked publication word during acquisition") })
        #expect(ring.publication.faults == fault + 1)
        #expect(events(in: ring) == [.gap(.overlappingCallback)])
    }
}
