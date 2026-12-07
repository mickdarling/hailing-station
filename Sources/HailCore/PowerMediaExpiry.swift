/// Schedules the next power telemetry read from a live binding's monotonic Media deadline.
@MainActor
public final class PowerMediaExpiry {
    public struct Deadline: Equatable, Sendable {
        public let binding: AmbientAudioBinding
        public let instant: ContinuousClock.Instant

        public init(binding: AmbientAudioBinding, instant: ContinuousClock.Instant) {
            self.binding = binding
            self.instant = instant
        }
    }

    public typealias Sleep = @MainActor (ContinuousClock.Instant) async throws -> Void

    private let sleep: Sleep
    private(set) var armed: (deadline: Deadline, task: Task<Void, Never>)?

    public init(sleep: @escaping Sleep = { try await Task.sleep(until: $0, clock: .continuous) }) {
        self.sleep = sleep
    }

    public func update(
        _ deadlines: [Deadline], at instant: ContinuousClock.Instant,
        onWake: @escaping @MainActor (Deadline) -> Void
    ) {
        let next = deadlines.filter { $0.instant > instant }.min { $0.instant < $1.instant }
        // Keep an armed binding when several windows have the same earliest deadline.
        if let armed, armed.deadline.instant == next?.instant, deadlines.contains(armed.deadline) { return }
        armed?.task.cancel()
        armed = next.map { deadline in
            let task = Task { [weak self, sleep] in
                do {
                    try await sleep(deadline.instant)
                    try Task.checkCancellation()
                    guard let self else { return }
                    self.armed = nil
                    onWake(deadline)
                } catch {}
            }
            return (deadline, task)
        }
    }
}
