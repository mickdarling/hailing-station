#if os(macOS)
import AVFAudio
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import HailCore

extension PathBTests.Framing {
    @Test func ordinaryTapReturnsWhileOptionalAllocatorIsBlocked() async throws {
        let fixture = PathBFixture()
        let tap = Mutex<AudioEngineOperations.Tap?>(nil)
        fixture.onMicInstall = { callback in tap.withLock { $0 = callback } }
        let allocated = DispatchSemaphore(value: 0)
        let callbackReturned = DispatchSemaphore(value: 0)
        let native = AmbientEchoTapRing.Storage.live
        fixture.storage = .init(allocate: { bytes in
            allocated.signal()
            #expect(callbackReturned.wait(timeout: .now() + .seconds(2)) == .success)
            return native.allocate(bytes)
        }, release: native.release)
        Thread.detachNewThread {
            guard allocated.wait(timeout: .now() + .seconds(2)) == .success else { return }
            defer { callbackReturned.signal() }
            guard let callback = tap.withLock({ $0 }),
                  let buffer = try? PathBFixture.buffer(4_800, sample: { _ in 2_000 }) else { return }
            callback(buffer, PathBFixture.stamp(0))
        }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        try await fixture.waitForEncode(1)
        await streamer.stop()
        #expect(await fixture.wire.payloads.first?.pathBSamples[800] == 2_000)
    }

    @Test func testMacAEC3AddsNoTapAllocationsOrLocks() async throws {
        try checkTapOperations()
        let fixture = PathBFixture()
        let allocatorCalls = Atomic(0)
        let drainEntered = DispatchSemaphore(value: 0)
        let tapReturned = DispatchSemaphore(value: 0)
        let blocked = Atomic(false)
        let returnedBeforeDrain = Atomic(false)
        let native = AmbientEchoTapRing.Storage.live
        var storage = AmbientEchoTapRing.Storage(allocate: { bytes in
            allocatorCalls.wrappingAdd(1, ordering: .relaxed)
            return native.allocate(bytes)
        }, release: native.release)
        storage.duringDrainCopy = {
            guard blocked.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { return }
            drainEntered.signal()
            let returned = tapReturned.wait(timeout: .now() + .seconds(2)) == .success
            returnedBeforeDrain.store(returned, ordering: .relaxed)
        }
        fixture.storage = storage
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        let mic = try #require(fixture.micTap)
        let render = try #require(fixture.renderTap)
        Thread.detachNewThread {
            guard drainEntered.wait(timeout: .now() + .seconds(2)) == .success else { return }
            defer { tapReturned.signal() }
            guard let buffer = try? PathBFixture.buffer(4_800, sample: { _ in 2_000 }) else { return }
            render(buffer, PathBFixture.stamp(10_560))
            mic(buffer, PathBFixture.stamp(9_600))
        }
        try fixture.render(through: 10_560)
        try fixture.mic()
        try await fixture.waitForEncode(3)
        await streamer.stop()
        let callbackWasIndependent = blocked.load(ordering: .relaxed) && returnedBeforeDrain.load(ordering: .relaxed)
        #expect(callbackWasIndependent)
        #expect(allocatorCalls.load(ordering: .relaxed) == 1)
    }

    private func checkTapOperations() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/HailCore")
        let capture = try String(contentsOf: sources.appendingPathComponent("Capture.swift"), encoding: .utf8)
        let reference = try String(contentsOf: sources.appendingPathComponent("AmbientEchoReferenceCapture.swift"),
                                   encoding: .utf8)
        // Explicitly audit the callback operations. Timing under contention alone cannot detect an uncontended lock.
        #expect(capture.contains("""
                operations.installTap(engine) { @Sendable buffer, time in
                    delivered.increment()
                    guard endingAdmission?.isPaused != true,
                          let ownedBuffer = AudioCaptureAdmission.copy(buffer, through: admission) else { return }
                    #if os(macOS)
                    if let runID, let installation {
                        continuation.yield(ownedBuffer.stamped(run: runID, installation: installation, time: time))
                        return
                    }
                    #endif
                    continuation.yield(ownedBuffer)
                }
        """))
        #expect(reference.contains("""
            private nonisolated static func callback(_ port: AmbientEchoTapPort) -> AudioEngineOperations.Tap {
                { buffer, time in
                    port.withStampedRing { ring, stamp in
                        ring.submit(buffer, timing: AmbientEchoTapRing.Timing(time), stamp: stamp)
                    }
                }
            }
        """))
    }
}
#endif
