// swiftlint:disable file_length
import AVFAudio
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import HailCore

@Suite struct AmbientEchoTapRingTests {
    @Test func overflowFollowsLastRetainedBlockEvenWithoutAnotherCallback() throws {
        let ring = AmbientEchoTapRing()
        let buffer = try EchoTapFixture.buffer(frames: 3)
        let capacity = AmbientEchoTapRing.capacity
        for index in 0...capacity {
            let timing = AmbientEchoTapRing.Timing(AVAudioTime(sampleTime: Int64(index) * 3, atRate: 48_000))
            ring.submit(buffer, timing: timing)
        }
        var samples: [Int64?] = []
        var gaps: [AmbientEchoTapRing.Gap] = []
        ring.drain { event in
            switch event {
            case .block(let block):
                #expect(gaps.isEmpty)
                samples.append(block.timing.sampleTime)
            case .gap(let gap): gaps.append(gap)
            }
        }
        #expect(samples == (0..<capacity).map { Int64($0) * 3 })
        #expect(gaps == [.overflow])
        ring.drain { _ in Issue.record("A drained slot or gap was returned twice") }

        ring.submit(buffer, timing: .init(AVAudioTime(hostTime: 42)))
        var next: [AmbientEchoTapRing.Block] = []
        ring.drain { if case .block(let block) = $0 { next.append(block) } }
        #expect(next.map(\.timing.hostTime) == [42])
        #expect(next.map(\.timing.sampleTime) == [nil])
        #expect(next.first?.pcm == [EchoTapFixture.bytes(buffer)])
    }

    @Test func interleavedPCMRetainsItsNativeLayout() throws {
        let ring = AmbientEchoTapRing()
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 32_000,
                                                 channels: 2, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
        buffer.frameLength = 2
        let data = try #require(buffer.int16ChannelData)
        for (index, sample) in [Int16(1), -2, 3, -4].enumerated() { data[0][index] = sample }
        ring.submit(buffer, timing: .init(AVAudioTime(hostTime: 2, sampleTime: 0, atRate: 32_000)))
        var observed: [AmbientEchoTapRing.Block] = []
        ring.drain { if case .block(let block) = $0 { observed.append(block) } }
        let block = try #require(observed.first)
        #expect(observed.count == 1 && block.frameCount == 2)
        #expect(block.format.mBytesPerFrame == 4)
        #expect(block.pcm == EchoTapFixture.planes(buffer))
    }

    @Test func oversizedInputMarksAGapWithoutInventingAudio() throws {
        let ring = AmbientEchoTapRing()
        let buffer = try EchoTapFixture.buffer(frames: AmbientEchoTapRing.maximumFrames + 1)
        ring.submit(buffer, timing: .init(AVAudioTime(hostTime: 12)))
        var gaps: [AmbientEchoTapRing.Gap] = []
        ring.drain { event in
            switch event {
            case .gap(let gap): gaps.append(gap)
            case .block: Issue.record("An oversized span produced PCM")
            }
        }
        #expect(gaps == [.unsupportedBuffer])
    }

    @Test func producerCompletesWhileConsumerAndAllocatorAreBlocked() async throws {
        let audit = StorageAudit()
        let ring = AmbientEchoTapRing(storage: audit.storage)
        let consumerEntered = DispatchSemaphore(value: 0)
        let releaseConsumer = DispatchSemaphore(value: 0)
        let consumerReturned = DispatchSemaphore(value: 0)
        let producerReturned = DispatchSemaphore(value: 0)
        let consumerWasReleased = Atomic(false)
        let buffer = try EchoTapFixture.buffer(frames: 4)
        let timing = AmbientEchoTapRing.Timing(AVAudioTime(hostTime: 11))
        ring.submit(buffer, timing: timing)
        // Only the synthetic consumer holds this lock. The injected storage operations also need it.
        defer { releaseConsumer.signal() }
        startEchoTapTestThread {
            defer { consumerReturned.signal() }
            ring.drain { _ in
                audit.counts.withLock { _ in
                    consumerEntered.signal()
                    let released = releaseConsumer.wait(timeout: .now() + .seconds(60)) == .success
                    consumerWasReleased.store(released, ordering: .relaxed)
                }
            }
        }
        try #require(await observed(consumerEntered))
        let owned = try #require(AudioCaptureBuffer(copying: buffer))
        startEchoTapTestThread {
            defer { producerReturned.signal() }
            ring.submit(owned.pcmBuffer, timing: timing)
        }
        try #require(await observed(producerReturned))
        releaseConsumer.signal()
        try #require(await observed(consumerReturned))
        let released = consumerWasReleased.load(ordering: .relaxed)
        #expect(released)
        #expect(audit.counts.withLock { $0.allocations } == 1)
        #expect(audit.counts.withLock { $0.releases } == 0)
        var frames: [UInt32] = []
        ring.drain { if case .block(let block) = $0 { frames.append(block.frameCount) } }
        #expect(frames == [4])
    }

    // Use a native thread for the bounded wait so the test leaves the Swift executor free.
    private func observed(_ signal: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            startEchoTapTestThread {
                continuation.resume(returning: signal.wait(timeout: .now() + .seconds(20)) == .success)
            }
        }
    }

    @MainActor
    @Test func retirementWaitsForInFlightInvocationAndReleasesOffItsThread() throws {
        let audit = StorageAudit()
        let port = try AmbientEchoTapPort(AmbientEchoTapRing(storage: audit.storage))
        defer { port.close(); port.retire() }
        let callbackEntered = DispatchSemaphore(value: 0)
        let resumeCallback = DispatchSemaphore(value: 0)
        let callbackReturned = DispatchSemaphore(value: 0)
        defer { resumeCallback.signal() }
        startEchoTapTestThread {
            defer { callbackReturned.signal() }
            port.withRing { _ in
                callbackEntered.signal()
                #expect(resumeCallback.wait(timeout: .now() + .seconds(5)) == .success)
            }
        }
        try #require(callbackEntered.wait(timeout: .now() + .seconds(3)) == .success)
        port.close()
        var tick: (@MainActor @Sendable () -> Void)?
        port.retire { tick = $0 }
        #expect(audit.counts.withLock { $0.releases } == 0)
        port.withRing { _ in Issue.record("Closed tap accepted a late callback") }
        let poll = try #require(tick)

        resumeCallback.signal()
        try #require(callbackReturned.wait(timeout: .now() + .seconds(3)) == .success)
        poll()
        #expect(audit.counts.withLock { $0.releases } == 1)
        #expect(audit.counts.withLock { $0.releasedOnMain })

        let replacement = try AmbientEchoTapPort(AmbientEchoTapRing())
        defer { replacement.close(); replacement.retire() }
        port.withRing { _ in Issue.record("A previous tap reached the replacement ring") }
        var delivered = false
        replacement.withRing { _ in delivered = true }
        #expect(delivered)
    }
}

private final class StorageAudit: Sendable {
    struct Counts {
        var allocations = 0
        var releases = 0
        var releasedOnMain = false
    }

    let counts = Mutex(Counts())
    var storage: AmbientEchoTapRing.Storage {
        .init(allocate: { bytes in
            self.counts.withLock { $0.allocations += 1 }
            return AmbientEchoTapRing.Storage.live.allocate(bytes)
        }, release: { pointer in
            self.counts.withLock {
                $0.releases += 1
                $0.releasedOnMain = Thread.isMainThread
            }
            AmbientEchoTapRing.Storage.live.release(pointer)
        })
    }
}

extension AmbientEchoTapRingTests {
    @MainActor
    @Test func aSlotStaysPinnedBetweenPlaneCopiesEvenWithACompetingDrain() throws {
        let copying = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let firstCopy = Atomic(true)
        let resumed = Atomic(false)
        var storage = AmbientEchoTapRing.Storage.live
        storage.duringDrainCopy = {
            guard firstCopy.exchange(false, ordering: .relaxed) else { return }
            copying.signal()
            resumed.store(resume.wait(timeout: .now() + .seconds(5)) == .success, ordering: .relaxed)
        }
        let ring = AmbientEchoTapRing(storage: storage)
        let original = try EchoTapFixture.buffer(frames: 3, channels: 2)
        let replacement = try EchoTapFixture.buffer(frames: 3, channels: 2)
        replacement.floatChannelData?[1][0] = -0.5
        let timing = AmbientEchoTapRing.Timing(AVAudioTime(hostTime: 3))
        for _ in 0..<AmbientEchoTapRing.capacity { ring.submit(original, timing: timing) }
        let full = ring.publication
        let finished = DispatchSemaphore(value: 0)
        let events = Mutex([AmbientEchoTapRing.Event]())
        Thread.detachNewThread {
            ring.drain { event in events.withLock { $0.append(event) } }
            finished.signal()
        }
        defer { resume.signal() }
        // Keep the controller on the main thread until it releases the native drainer.
        try #require(copying.wait(timeout: .now() + .seconds(5)) == .success)
        let competing = ring.drain { _ in Issue.record("A second drain entered during the PCM copy") }
        #expect(competing == nil)
        ring.submit(replacement, timing: timing)
        #expect(ring.publication.cursor == full.cursor)
        #expect(ring.publication.faults == full.faults + 1)
        resume.signal()
        try #require(finished.wait(timeout: .now() + .seconds(5)) == .success)
        let didResume = resumed.load(ordering: .relaxed)
        #expect(didResume)
        let first = events.withLock { $0.first }
        guard case .block(let block) = first else { Issue.record("The first retained block was lost"); return }
        #expect(block.pcm == EchoTapFixture.planes(original))
        var trailing: [AmbientEchoTapRing.Gap] = []
        ring.drain { if case .gap(let gap) = $0 { trailing.append(gap) } }
        #expect(trailing == [.overflow])
    }

    @Test func drainingWatermarkDoesNotIncludePublicationsMadeDuringTheCallout() throws {
        let ring = AmbientEchoTapRing()
        let buffer = try EchoTapFixture.buffer(frames: 3)
        let timing = AmbientEchoTapRing.Timing(AVAudioTime(hostTime: 3))
        ring.submit(buffer, timing: timing)
        let first = try #require(ring.drain { _ in ring.submit(buffer, timing: timing) })
        #expect(first.cursor != ring.publication.cursor)
        #expect(first.faults == ring.publication.faults)
        #expect(ring.drain { _ in } == ring.publication)
    }

    @MainActor
    @Test func carry5StampedTapRetirementReleasesStorageOffTapWithNoConsumerCalloutLock() throws {
        let audit = StorageAudit()
        let ingress = AmbientEchoReferenceFeed.Ingress()
        ingress.admission = AudioCaptureAdmission().enableEpochSnapshot()
        let port = try AmbientEchoTapPort(AmbientEchoTapRing(storage: audit.storage, ingress: ingress))
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            port.withStampedRing { _, stamp in
                #expect(stamp?.admission == 0)
                entered.signal()
                #expect(resume.wait(timeout: .now() + .seconds(5)) == .success)
            }
            returned.signal()
        }
        defer { resume.signal(); port.close(); port.retire() }
        try #require(entered.wait(timeout: .now() + .seconds(3)) == .success)
        port.close()
        var retire: (@MainActor @Sendable () -> Void)?
        port.retire { retire = $0 }
        #expect(audit.counts.withLock { $0.releases } == 0)
        resume.signal()
        try #require(returned.wait(timeout: .now() + .seconds(3)) == .success)
        let finishRetirement = try #require(retire)
        finishRetirement()
        #expect(audit.counts.withLock { $0.releases == 1 && $0.releasedOnMain })
    }
}
