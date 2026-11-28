import Dispatch
import Synchronization
import Testing

@Suite struct WaitUntilTests {
    @Test func aStallDoesNotSpendTheNextPoll() async throws {
        let polls = Mutex(0)
        try await waitUntil(timeout: .milliseconds(10)) {
            let first = polls.withLock { count in
                count += 1
                return count == 1
            }
            if first { try await Task.sleep(for: .milliseconds(20)) }
            return !first
        }
        #expect(polls.withLock { $0 } == 2)
    }

    @Test func wallClockBoundsAPredicateThatDoesNotRespondToCancellation() async {
        let (release, resume) = AsyncStream<Void>.makeStream()
        let held = Task {
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
        }
        defer { resume.finish() }
        // If the watchdog regresses, finish the held task so the missing timeout fails the test.
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(15)) { resume.finish() }
        let entered = Mutex(false)

        await withKnownIssue("Deliberately blocked waitUntil predicate") {
            await #expect(throws: SocketTestError.self) {
                try await waitUntil(wallTimeout: .seconds(5), file: "test-predicate.swift", line: 42) {
                    entered.withLock { $0 = true }
                    await held.value
                    return true
                }
            }
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("waitUntil wall-clock deadline at test-predicate.swift:42") }
        }
        #expect(entered.withLock { $0 })
    }
}
