import Dispatch
import Foundation
import Synchronization
import Testing
@testable import HailCore

@Suite(.timeLimit(.minutes(1))) struct ReplySegmentOnsetShutdownTests {
    @Test(arguments: [false, true])
    func stoppedObservationCannotAnalyseOrFireEvenAfterReplacement(_ replace: Bool) async throws {
        let fixture = OnsetFixture()
        let guarder = fixture.guarder
        let authorization = Mutex(fixture.input)
        let calls = Mutex(0)
        guarder.configureSegmentOnset(input: { authorization.withLock { $0 } }, onOnset: {
            calls.withLock { $0 += 1 }
        })
        guarder.segmentOnsetGate.openWindow()
        try fixture.calibrate()
        #expect(try !fixture.feed(-20, seconds: 0.2))
        fixture.clock.advance(by: .milliseconds(300))
        let blocked = BlockedObservation.start(on: guarder)
        defer { blocked.resume.signal() }
        try #require(await blocked.read.wait(), "read observation authorization")
        fixture.privacy = true
        fixture.ambient = false
        fixture.window = nil
        authorization.withLock { $0 = fixture.input }
        guarder.segmentOnsetGate.closeWindow()
        let tapUpdated = OnsetSignal()
        Thread {
            guarder.stopSegmentOnset()
            if replace {
                guarder.configureSegmentOnset(input: { authorization.withLock { $0 } }, onOnset: {
                    calls.withLock { $0 += 1 }
                })
            }
            tapUpdated.signal()
        }.start()
        try #require(await tapUpdated.wait(), "stop or replace the tap while the authorization observer is parked")
        let before = guarder.segmentOnsetGate.diagnostics
        blocked.resume.signal()
        try #require(await blocked.done.wait(), "finish the released observation")
        #expect(!blocked.resume.timedOut, "stopSegmentOnset() while the authorization observer is parked")
        let after = guarder.segmentOnsetGate.diagnostics
        #expect(after.levels.counts == before.levels.counts)
        #expect(after.floors.counts == before.floors.counts)
        #expect(after.onsets == before.onsets)
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func stopWaitsForAnAlreadyRunningCallback() async throws {
        let fixture = OnsetFixture()
        let guarder = fixture.guarder
        let entered = OnsetSignal()
        let release = OnsetRelease()
        let observed = OnsetSignal()
        let stopping = OnsetSignal()
        let stopped = OnsetSignal()
        let stopReturned = DispatchSemaphore(value: 0)
        let completion = Mutex((callback: false, atStop: false))
        guarder.configureSegmentOnset(input: { [input = fixture.input] in input }, onOnset: {
            entered.signal()
            release.wait()
            completion.withLock { $0.callback = true }
        })
        guarder.segmentOnsetGate.openWindow()
        try fixture.calibrate()
        fixture.clock.advance(by: .milliseconds(300))
        // Sync test bodies can occupy every cooperative thread on a small runner, leaving the global
        // queue unable to start an observer (CI run 40456158789). Use dedicated threads and await waits.
        Thread {
            defer { observed.signal() }
            guard let buffer = try? onsetPCM(-35, seconds: 0.3) else { return }
            guarder.observeSegmentOnset(buffer)
        }.start()
        defer { release.signal() }
        try #require(await entered.wait(), "enter the onset callback")
        Thread {
            stopping.signal()
            guarder.stopSegmentOnset()
            completion.withLock { $0.atStop = $0.callback }
            stopReturned.signal()
            stopped.signal()
        }.start()
        try #require(await stopping.wait(), "start stopSegmentOnset() during the callback")
        #expect(await waitForStopReturn(stopReturned) == .timedOut)
        release.signal()
        try #require(await stopped.wait(), "finish stopSegmentOnset() after callback release")
        #expect(completion.withLock { $0.atStop }, "stop returned before the callback completed")
        #expect(completion.withLock { $0.callback })
        try #require(await observed.wait(), "finish the observation after callback release")
        #expect(!release.timedOut, "release the running onset callback")
        #expect(guarder.segmentOnsetGate.diagnostics.onsets == 1)
    }
}

/// An observation of 300 ms at −20 dBFS that blocks just after reading authorization until `resume` is signalled.
private struct BlockedObservation {
    let read = OnsetSignal()
    let resume = OnsetRelease()
    let done = OnsetSignal()

    static func start(on guarder: AmbientReplyEchoGuard) -> Self {
        let blocked = Self()
        Thread {
            defer { blocked.done.signal() }
            guard let buffer = try? onsetPCM(-20, seconds: 0.3) else { return }
            guarder.observeSegmentOnset(buffer, afterAuthorization: {
                blocked.read.signal()
                blocked.resume.wait()
            })
        }.start()
        return blocked
    }
}

/// The observer can let go of the tap independently when stop is stuck acquiring its lock.
private final class OnsetRelease: Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let expired = Mutex(false)

    var timedOut: Bool { expired.withLock { $0 } }

    func signal() { release.signal() }

    func wait() {
        let timedOut = release.wait(timeout: .now() + .seconds(15)) == .timedOut
        expired.withLock { $0 = timedOut }
    }
}

/// A signal sent before the test is scheduled is buffered. Cancelling the suite also unblocks the waiter.
private struct OnsetSignal: Sendable {
    private let event = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))

    func signal() {
        event.continuation.yield(())
        event.continuation.finish()
    }

    func wait() async -> Bool {
        var iterator = event.stream.makeAsyncIterator()
        return await iterator.next() != nil
    }
}

/// The callback remains held by the test for the whole 20 ms exclusion check.
private func waitForStopReturn(_ semaphore: DispatchSemaphore) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        Thread {
            continuation.resume(returning: semaphore.wait(timeout: .now() + .milliseconds(20)))
        }.start()
    }
}
