#if os(macOS)
import AVFAudio
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import HailCore

extension PathBTests.AmbientWiringPathBFraming {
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
        defer { allocated.signal() }
        try await startCallback(during: allocated, returned: callbackReturned) { buffer in
            tap.withLock { $0 }?(buffer, PathBFixture.stamp(0))
        }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        try await fixture.waitForEncode(1)
        await streamer.stop()
        #expect(await fixture.wire.payloads.first?.pathBSamples[800] == 2_000)
    }

    @Test func testMacAEC3AddsNoTapAllocationsOrLocks() async throws {
        if ProcessInfo.processInfo.environment[TapCounters.childVariable] == "1" {
            try measureTapCallbacks()
            return
        }
        try await TapCounters.runInChild()
        try await callbacksReturnDuringDrain()
    }

    private func callbacksReturnDuringDrain() async throws {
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
        try await fixture.warmUpReply(encoding: 1)
        let mic = try #require(fixture.micTap)
        let render = try #require(fixture.renderTap)
        defer { drainEntered.signal() }
        try await startCallback(during: drainEntered, returned: tapReturned) { buffer in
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

    private func startCallback(
        during ready: DispatchSemaphore, returned: DispatchSemaphore,
        _ callback: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async throws {
        let threadReady = Atomic(false)
        let input = try #require(AudioCaptureBuffer(copying: PathBFixture.buffer(4_800) { _ in 2_000 }))
        Thread.detachNewThread {
            threadReady.store(true, ordering: .releasing)
            ready.wait()
            defer { returned.signal() }
            callback(input.pcmBuffer)
        }
        try await PathBFixture.wait { threadReady.load(ordering: .acquiring) }
    }

    private func measureTapCallbacks() throws {
        let counters = try TapCounters()
        let mutex = Mutex(0)
        let control = counters.measure {
            mutex.withLock { $0 += 1 }
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: 128, alignment: 16)
            bytes.storeBytes(of: UInt8(1), as: UInt8.self)
            bytes.deallocate()
        }
        try #require(control.allocations > 0 && control.locks > 0)

        let fixture = PathBFixture()
        let prepared = AmbientEchoReferenceCapture.LiveRender.Prepared(storage: .live)
        let render = try #require(AmbientEchoReferenceCapture.LiveRender.make(
            engine: fixture.engine, native: fixture.nativeTap, prepared: prepared
        ))
        defer { render.close() }
        let pcm = try PathBFixture.buffer(480) { _ in 2_000 }
        let time = PathBFixture.stamp(0)
        let renderTap = try #require(fixture.renderTap)
        for _ in 0..<8 { renderTap(pcm, time) }
        render.drain { _ in }
        let renderCounts = counters.measure(repetitions: 8) { renderTap(pcm, time) }
        #expect(renderCounts == .init(allocations: 0, locks: 0))

        let baseline = try measureMic(counters, pcm: pcm, time: time, stamped: false)
        let stamped = try measureMic(counters, pcm: pcm, time: time, stamped: true)
        try #require(baseline.allocations > 0)
        #expect(stamped == baseline)
        print(TapCounters.completion)
    }

    private func measureMic(_ counters: TapCounters, pcm: AVAudioPCMBuffer, time: AVAudioTime,
                            stamped: Bool) throws -> TapCounters.Counts {
        let engine = AVAudioEngine()
        var tap: AudioEngineOperations.Tap?
        let operations = AudioEngineOperations(installTap: { _, callback in tap = callback },
                                               removeTap: { _ in tap = nil }, start: { _ in },
                                               stop: { _ in }, isRunning: { _ in false })
        let input = AVAudioEngineCapture(engine: engine, notificationCenter: .default, operations: operations)
        if stamped {
            let guarder = AmbientReplyEchoGuard()
            let routing = CaptureReplyRouting(engine: engine, route: ReplyRoute(),
                                              echoGuard: guarder, cancelsEcho: false)
            input.liveEcho = AmbientLiveEchoCapture(engine: engine, routing: routing, guard: guarder,
                                                    options: .init(preference: .init(enabled: true)) { nil })
        }
        // Keeping the stream alive with no consumer exercises the same owned-copy and yield in both taps.
        let stream = try input.start()
        defer { input.stop() }
        return try withExtendedLifetime(stream) {
            let callback = try #require(tap)
            for _ in 0..<32 { callback(pcm, time) }
            return counters.measure(repetitions: 16) { callback(pcm, time) }
        }
    }
}

#endif
