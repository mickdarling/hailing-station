import Synchronization
import Testing
@testable import HailDaemonKit

@Suite struct HerdrMutationQueueTests {
    @Test(arguments: [false, true])
    func queuedMutationStopsWhilePredecessorStillWaits(_ cancel: Bool) async throws {
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        let (queuedEntered, signalQueuedEntry) = AsyncStream<Void>.makeStream()
        let watchdogFired = Mutex(false)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            watchdogFired.withLock { $0 = true }
            signalStart.finish()
            release.finish()
            signalQueuedEntry.finish()
        }
        defer {
            watchdog.cancel()
            release.finish()
            signalQueuedEntry.finish()
        }
        let fake = FakeHerdrTransport(timeout: .milliseconds(250), beforeReply: { request in
            guard request.params.target == "w1:p1" else { return }
            signalStart.yield(())
            signalStart.finish()
            var iterator = pending.makeAsyncIterator()
            _ = await iterator.next()
        })
        let queuedTimeout = Mutex<Duration?>(nil)
        let transport = MutationQueueTransport(fake: fake) {
            guard let timeout = queuedTimeout.withLock({ $0 }) else { return .seconds(60) }
            signalQueuedEntry.finish()
            return timeout
        }
        let adapter = HerdrAdapter(transport: transport)
        let first = Task { try await adapter.escape("w1:p1", binding: nil) }
        var iterator = started.makeAsyncIterator()
        try #require(await iterator.next() != nil)

        queuedTimeout.withLock { $0 = cancel ? .seconds(60) : fake.timeout }
        await expectQueuedMutationStops(cancel: cancel, entered: queuedEntered, on: adapter)
        #expect(!watchdogFired.withLock { $0 })
        #expect(fake.requests.map(\.params.target) == ["w1:p1"])
        #expect(transport.enteredRequests.map(\.params.target) == ["w1:p1"])
        release.finish()
        _ = await first.result
    }

    private func expectQueuedMutationStops(cancel: Bool, entered: AsyncStream<Void>, on adapter: HerdrAdapter) async {
        let queued = Task { try await adapter.escape("w1:p2", binding: nil) }
        if cancel {
            var iterator = entered.makeAsyncIterator()
            _ = await iterator.next()
            await cancelQueuedMutation(queued, on: adapter)
            await #expect(throws: CancellationError.self) { try await queued.value }
        } else {
            await #expect(throws: AdapterError.deliveryFailed("socket_timeout")) { try await queued.value }
        }
    }

    // Take the actor after the deadline read so cancellation happens after the waiter suspends.
    private func cancelQueuedMutation(_ task: Task<Void, any Error>, on adapter: isolated HerdrAdapter) {
        task.cancel()
    }
}

private final class MutationQueueTransport: HerdrTransport {
    private let fake: FakeHerdrTransport
    private let timeoutForMutation: @Sendable () -> Duration
    private let entries = Mutex<[HerdrRequest]>([])

    init(fake: FakeHerdrTransport, timeoutForMutation: @escaping @Sendable () -> Duration) {
        self.fake = fake
        self.timeoutForMutation = timeoutForMutation
    }

    var timeout: Duration { timeoutForMutation() }
    var enteredRequests: [HerdrRequest] { entries.withLock { $0 } }

    func exchange(
        _ request: HerdrRequest, matching endpoint: HerdrSocketIdentity?, deadline: ContinuousClock.Instant,
        launch: CommandLaunch?
    ) async throws -> HerdrReply {
        entries.withLock { $0.append(request) }
        return try await fake.exchange(request, matching: endpoint, deadline: deadline, launch: launch)
    }
}
