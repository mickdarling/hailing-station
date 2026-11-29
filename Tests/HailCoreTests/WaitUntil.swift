import Dispatch
import Foundation
import Testing
import HailTestSupport

// Fixture watchdog (#704). Only completed poll intervals spend the budget. A stalled executor or a
// hop to a busy actor cannot consume polls the test never got to run. Product deadlines use their own clocks.
func waitUntil(
    timeout: Duration = .seconds(10),
    wallTimeout: DispatchTimeInterval = .seconds(120),
    file: String = #fileID,
    line: Int = #line,
    _ condition: @escaping @Sendable () async throws -> Bool
) async throws {
    _ = StallWatchdog.started // #704: names what stalls the pool, on CI only
    let (stream, completion) = AsyncThrowingStream<Void, any Error>.makeStream()
    let timer = DispatchSource.makeTimerSource()
    timer.schedule(deadline: .now() + wallTimeout)
    timer.setEventHandler { completion.finish(throwing: WaitUntilFailure.wallClock) }
    timer.activate()
    defer { timer.cancel() }

    // Joining the poll task would block the caller if a predicate ignored cancellation.
    let work = Task {
        do {
            try await pollUntil(timeout: timeout, condition)
            completion.finish()
        } catch {
            completion.finish(throwing: error)
        }
    }
    defer { work.cancel() }

    do {
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
        try Task.checkCancellation()
    } catch let failure as WaitUntilFailure {
        let message = switch failure {
        case .wallClock: "waitUntil wall-clock deadline at \(file):\(line) (\(wallTimeout))"
        case .pollBudget(let detail): "waitUntil gave up at \(file):\(line) \(detail)"
        }
        Issue.record(Comment(rawValue: message))
        throw SocketTestError.conditionTimedOut(file: file, line: line)
    }
}

private enum WaitUntilFailure: Error {
    case wallClock
    case pollBudget(String)
}

private func pollUntil(timeout: Duration, _ condition: @Sendable () async throws -> Bool) async throws {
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
    throw WaitUntilFailure.pollBudget("after \(polls) polls in \(gaveUp); "
        + "longest check \(longestCheck), longest sleep overshoot \(longestOvershoot); true after the poll budget: "
        + "\(late) (checked in \(lateCheck)); connector opens since the wait began: "
        + ScriptedConnector.opens(since: start))
}
