@MainActor
final class ReplyEngineIdleStop {
    typealias Scheduler = @MainActor (Duration, @escaping @MainActor () -> Void) -> @MainActor () -> Void

    private let grace: Duration
    private let schedule: Scheduler
    private var cancelPending: (@MainActor () -> Void)?
    private var generation: UInt = 0

    init(grace: Duration, schedule: @escaping Scheduler = ReplyPlaybackController.sleepThenFire) {
        self.grace = grace
        self.schedule = schedule
    }

    func arm(_ stop: @escaping @MainActor () -> Void) {
        guard cancelPending == nil else { return }
        let armed = generation
        cancelPending = schedule(grace) { [weak self] in
            guard let self, generation == armed else { return }
            cancel()
            stop()
        }
    }

    func cancel() {
        generation &+= 1
        cancelPending?()
        cancelPending = nil
    }
}
