import Foundation
import Testing
import HailTestSupport

// Fixture watchdog (#704). Only completed poll intervals spend the budget. A stalled executor or a
// hop to a busy actor cannot consume polls the test never got to run. Product deadlines use their own clocks.
func waitUntil(
    timeout: Duration = .seconds(10),
    file: String = #fileID,
    line: Int = #line,
    _ condition: @escaping @Sendable () async throws -> Bool
) async throws {
    _ = StallWatchdog.started // #704: names what stalls the pool, on CI only
    let clock = ContinuousClock()
    let start = clock.now
    var remaining = timeout
    var polls = 0, longestCheck = Duration.zero, longestOvershoot = Duration.zero
    while remaining > .zero {
        try Task.checkCancellation()
        let checked = clock.now
        if try await condition() { return }
        polls += 1
        longestCheck = max(longestCheck, clock.now - checked)
        let slept = clock.now
        let interval = min(remaining, .milliseconds(5))
        try await Task.sleep(for: interval)
        remaining -= interval
        longestOvershoot = max(longestOvershoot, clock.now - slept - interval)
    }
    let gaveUp = clock.now - start, lateStart = clock.now
    let late = (try? await condition()) ?? false
    let lateCheck = clock.now - lateStart
    Issue.record(Comment(rawValue: "waitUntil gave up at \(file):\(line) after \(polls) polls in \(gaveUp); "
        + "longest check \(longestCheck), longest sleep overshoot \(longestOvershoot); true after the poll budget: "
        + "\(late) (checked in \(lateCheck)); connector opens since the wait began: "
        + ScriptedConnector.opens(since: start)))
    throw SocketTestError.conditionTimedOut(file: file, line: line)
}
