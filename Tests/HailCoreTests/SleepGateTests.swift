import Foundation
import Testing

actor SleepGate {
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    let firstSleep = AsyncStream<Void>.makeStream()

    func sleep(_: Duration) async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume() }
                waiters.append((id, continuation))
                firstSleep.continuation.finish()
            }
        } onCancel: {
            Task { await self.resume(id) }
        }
        // Cancellation can race fire() and win before its actor hop runs.
        try Task.checkCancellation()
    }

    func isWaiting() -> Bool { !waiters.isEmpty }

    func fire() {
        if let id = waiters.first?.id { resume(id) }
    }

    private func resume(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume()
    }
}

struct SleepGateTests {
    @Test func cancellingASuspendedSleepThrowsWithoutFire() async throws {
        let gate = SleepGate()
        let sleeper = Task { try await gate.sleep(.zero) }
        defer { sleeper.cancel() }
        try await waitUntil { await gate.isWaiting() }
        sleeper.cancel()

        // Bound the actual task completion even if the gate loses its continuation.
        do {
            try await waitUntil(wallTimeout: .seconds(5)) {
                _ = await sleeper.result
                return true
            }
        } catch {
            await gate.fire()
            throw error
        }
        await #expect(throws: CancellationError.self) { try await sleeper.value }
        #expect(await !gate.isWaiting())
        await gate.fire()
    }
}
