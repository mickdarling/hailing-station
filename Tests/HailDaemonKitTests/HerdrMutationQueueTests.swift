import Synchronization
import Testing
@testable import HailDaemonKit

@Suite struct HerdrMutationQueueTests {
    @Test(arguments: [false, true])
    func queuedMutationStopsWhilePredecessorStillWaits(_ cancel: Bool) async throws {
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        let watchdogFired = Mutex(false)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            watchdogFired.withLock { $0 = true }
            signalStart.finish()
            release.finish()
        }
        defer { watchdog.cancel() }
        let fake = FakeHerdrTransport(timeout: .milliseconds(250), beforeReply: { request in
            guard request.params.target == "w1:p1" else { return }
            signalStart.finish()
            var iterator = pending.makeAsyncIterator()
            _ = await iterator.next()
        })
        let adapter = HerdrAdapter(transport: fake)
        let first = Task { try await adapter.escape("w1:p1", binding: nil) }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()

        let queued = Task { try await adapter.escape("w1:p2", binding: nil) }
        if cancel {
            try await Task.sleep(for: .milliseconds(25))
            queued.cancel()
            await #expect(throws: CancellationError.self) { try await queued.value }
        } else {
            await #expect(throws: AdapterError.deliveryFailed("socket_timeout")) { try await queued.value }
        }
        #expect(!watchdogFired.withLock { $0 })
        #expect(fake.requests.map(\.params.target) == ["w1:p1"])
        release.finish()
        _ = await first.result
    }
}
