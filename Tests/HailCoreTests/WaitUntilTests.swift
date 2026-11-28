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
}
