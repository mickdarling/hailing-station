import Foundation
public import HailProtocol
import Synchronization

// Correlated and single-terminal fallback publication share one admission-and-enqueue boundary.
// swiftlint:disable file_length

/// Request minting, accepted stops and every reply transport commit share this lock.
/// Ticket marks are a separate audio-queue policy and never revoke request ownership.
enum ReplyConnectionStopGate {
    struct Control: Sendable {
        let id = UUID()
        let connection: UUID
        let cutoff: UInt64?
    }
    private struct Waiter: Sendable {
        let connection: UUID
        let continuation: CheckedContinuation<Void, Never>
    }
    private struct State {
        var position: UInt64 = 0
        var cutoffs: [UUID: UInt64] = [:]
        var controls: [UUID: Control] = [:]
        var waiters: [UUID: Waiter] = [:]
    }
    private static let state = Mutex(State())
    static func mint() -> UInt64 {
        state.withLock { $0.position += 1; return $0.position }
    }
    static func accept(_ connection: UUID) -> UInt64 {
        state.withLock { state in
            state.cutoffs[connection] = state.position
            return state.position
        }
    }
    /// Mute and playback-only dismissals order playback without accepting a request cutoff.
    static func captureControl(_ connection: UUID, cancellingRequests: Bool = true) -> Control {
        state.withLock { state in
            let control = Control(connection: connection, cutoff: cancellingRequests ? state.position : nil)
            if let cutoff = control.cutoff { state.cutoffs[connection] = cutoff }
            state.controls[control.id] = control
            return control
        }
    }
    static func forget(_ connection: UUID) {
        let waiters = state.withLock { state in
            state.cutoffs[connection] = nil
            state.controls = state.controls.filter { $0.value.connection != connection }
            return takeWaiters(connection, in: &state)
        }
        for waiter in waiters { waiter.resume() }
    }
    static func permits(_ request: HostReplyRequest, _ commit: () -> Bool = { true }) -> Bool {
        state.withLock { state in
            request.admissionPosition > (state.cutoffs[request.context.connectionID] ?? 0) && commit()
        }
    }
    @TaskLocal private static var committing: UUID?

    /// Nested prepared frames share the caller's synchronous batch/control check.
    /// Only synchronous transport handoff runs in this scope; it must never spawn an async publication.
    static func commit(_ connection: UUID, _ enqueue: () -> Bool) -> Bool {
        if committing == connection { return enqueue() }
        return state.withLock { state in
            guard !state.controls.values.contains(where: { $0.connection == connection }) else {
                ReplyStopScope.retry?.block()
                return false
            }
            return $committing.withValue(connection, operation: enqueue)
        }
    }
    static func commit(_ request: HostReplyRequest, _ enqueue: () -> Bool) -> Bool {
        state.withLock { state in
            let connection = request.context.connectionID
            guard request.admissionPosition > (state.cutoffs[connection] ?? 0) else { return false }
            guard !state.controls.values.contains(where: { $0.connection == connection }) else {
                ReplyStopScope.retry?.block()
                return false
            }
            return $committing.withValue(connection, operation: enqueue)
        }
    }
    /// Enqueue the unscoped device control before letting any newer reply frame commit.
    @discardableResult static func complete(_ control: Control?, _ enqueue: () -> Bool = { true }) -> Bool {
        guard let control else { return enqueue() }
        var waiters: [CheckedContinuation<Void, Never>] = []
        let sent = state.withLock { state in
            guard state.controls[control.id] != nil else { return false }
            let sent = enqueue()
            state.controls[control.id] = nil
            if !state.controls.values.contains(where: { $0.connection == control.connection }) {
                waiters = takeWaiters(control.connection, in: &state)
            }
            return sent
        }
        for waiter in waiters { waiter.resume() }
        return sent
    }
    static func waitForControl(_ connection: UUID) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiting = state.withLock { state in
                    guard !Task.isCancelled,
                          state.controls.values.contains(where: { $0.connection == connection }) else { return false }
                    state.waiters[id] = Waiter(connection: connection, continuation: continuation)
                    return true
                }
                if waiting { ReplyAudioEnqueueTesting.waitingForControl?() } else { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.continuation.resume()
        }
    }
    private static func takeWaiters(_ connection: UUID, in state: inout State)
        -> [CheckedContinuation<Void, Never>] {
        let waiters = state.waiters.filter { $0.value.connection == connection }
        for id in waiters.keys { state.waiters[id] = nil }
        return waiters.values.map(\.continuation)
    }
}

private final class ReplyPublicationRetry: Sendable {
    private let blocked = Mutex(false)
    func block() { blocked.withLock { $0 = true } }
    var isBlocked: Bool { blocked.withLock { $0 } }
}

private enum ReplyStopScope {
    @TaskLocal static var retry: ReplyPublicationRetry?
}

/// One daemon epoch, one global ordering. Stops and final transport enqueues take the same short lock.
final class ReplyAudioQueue: Sendable {
    static let targetLimit = 1024
    static let jobLimit = 1024
    static let stopResolutionDeadline: Duration = .milliseconds(250)
    // The CLI can queue for 24 hours, then extend its stream. Leave two hours for that stream and cleanup.
    static let jobLifetime: Duration = .seconds(26 * 3_600)
    enum Refusal: Error, Equatable { case capacity }
    struct Stop: Sendable {
        let id = UUID()
        let connection: UUID
        let position: UInt64
        let requestCutoff: UInt64?
        let control: ReplyConnectionStopGate.Control?
        var targets: Set<String>
        var associationsCaptured = false
        let beforeSnapshot: (@Sendable () async -> Void)?
    }
    private struct Job {
        let position: UInt64
        let releaseKey = UUID()
        let expires: ContinuousClock.Instant
        var reply: UUID?
        var target: String?
        var stream: UUID?
        var destination: UUID?
        var streaming = false
        var terminalOnly = false
        var barrierDeadline: ContinuousClock.Instant?
        var budgetExpired = false
        var budgetTask: Task<Void, Never>?
    }
    private struct State {
        let epoch = UUID()
        var position: UInt64 = 0
        var connections: Set<UUID> = []
        var selections: [UUID: AmbientSelection] = [:]
        var stops: [UUID: UInt64] = [:]
        var targets: [(key: String, position: UInt64)] = []
        var jobs: [Job] = []
        var floor: UInt64 = 0
        var unpublishedFloor: UInt64 = 0
        var skipped: [UInt64] = []
        var pending: [UUID: Stop] = [:]
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }
    enum Outcome: Equatable { case pending, stopped, waitBudget, expired, terminalOnly, sent(Bool) }
    private let state = Mutex(State())
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void
    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = ReplyAudioEnqueueTesting.clock ?? now
        sleepUntil = ReplyAudioEnqueueTesting.budgetSleep ?? { try await ContinuousClock().sleep(until: $0) }
    }
    private static func prune(_ state: inout State, at now: ContinuousClock.Instant) -> Bool {
        let count = state.jobs.count
        state.jobs.removeAll { job in
            guard now >= job.expires else { return false }
            job.budgetTask?.cancel()
            return true
        }
        return count != state.jobs.count
    }
    private func withPrunedState<T>(_ operation: (inout State) throws -> T) rethrows -> T {
        var waiters: [CheckedContinuation<Void, Never>] = []
        defer { for waiter in waiters { waiter.resume() } }
        return try state.withLock { state in
            if Self.prune(&state, at: now()) {
                waiters = Array(state.waiters.values)
                state.waiters.removeAll()
            }
            return try operation(&state)
        }
    }
    var outstandingCount: Int { state.withLock { $0.jobs.count } }
    var pendingStopCount: Int { state.withLock { $0.pending.count } }
    var waiterCount: Int { state.withLock { $0.waiters.count } }
    func ticket(frame: Frame? = nil) throws -> LocalReplyAudioTicket {
        try withPrunedState { state in
            guard state.jobs.count < Self.jobLimit else { throw Refusal.capacity }
            guard state.position < .max else { throw LocalReplyRefusal.internalFailure }
            state.position += 1
            state.jobs.append(Job(position: state.position, expires: now().advanced(by: Self.jobLifetime),
                                  reply: frame.flatMap { HostSession.replyID($0) }, target: frame?.target,
                                  stream: Self.audioStream(frame)))
            return LocalReplyAudioTicket(epoch: state.epoch, position: state.position,
                                         releaseKey: state.jobs.last?.releaseKey)
        }
    }
    /// Playback alone cannot cancel an outstanding request (#1644). Preserve the cutoff for an
    /// explicit pending_request stop or withdrawal, including one already dispatched.
    func captureDismissal(_ receipt: RightyoDismissReceipt, connection: UUID) -> Stop? {
        guard receipt.stopsPlayback else { return nil }
        let cancel = receipt.scope.contains("pending_request")
            || receipt.withdrawn > 0 || receipt.alreadyDelivered > 0
        return captureStop(connection, orderingControl: true, cancellingRequests: cancel)
    }

    /// Acceptance and the cutoff share the final-enqueue lock. A vanished connection accepts nothing.
    @discardableResult func captureStop(
        _ connection: UUID, orderingControl: Bool = false, cancellingRequests: Bool = true
    ) -> Stop? {
        let stop = state.withLock { state -> Stop? in
            guard state.connections.contains(connection) else { return nil }
            let selection = state.selections[connection]
            let destinations = Self.destinationTargets(connection, in: state)
            let targets = Set(selection?.target.map { [$0] } ?? []).union(destinations)
            let control = orderingControl
                ? ReplyConnectionStopGate.captureControl(connection, cancellingRequests: cancellingRequests) : nil
            let cutoff = cancellingRequests ? (control?.cutoff ?? ReplyConnectionStopGate.accept(connection)) : nil
            let stop = Stop(connection: connection, position: state.position,
                            requestCutoff: cutoff, control: control, targets: targets,
                            beforeSnapshot: ReplyAudioEnqueueTesting.beforeStopSnapshot)
            state.pending[stop.id] = stop
            Self.mark(connection, targets: destinations, through: stop.position, in: &state)
            return stop
        }
        if let stop {
            let timeout = ReplyAudioEnqueueTesting.stopTimeout
            Task { [weak self] in
                if let timeout { await timeout() } else { try? await Task.sleep(for: Self.stopResolutionDeadline) }
                self?.resolve(stop, targets: nil)
            }
        }
        return stop
    }
    /// Host stop associations only; delayed snapshots can never advance the accepted cutoff.
    func stop(_ connection: UUID, targets: Set<String>, through position: UInt64? = nil) {
        state.withLock { state in
            guard state.connections.contains(connection) else { return }
            Self.mark(connection, targets: targets.union(Self.destinationTargets(connection, in: state)),
                      through: position ?? state.position, in: &state)
        }
    }
    private static func mark(_ connection: UUID, targets: Set<String>, through position: UInt64,
                             in state: inout State) {
        if state.connections.contains(connection) {
            state.stops[connection] = max(state.stops[connection] ?? 0, position)
        }
        for target in targets.sorted() {
            let previous = state.targets.last { $0.key == target }?.position ?? 0
            state.targets.removeAll { $0.key == target }
            state.targets.append((target, max(previous, position)))
        }
        let overflow = max(0, state.targets.count - Self.targetLimit)
        for entry in state.targets.prefix(overflow) { state.floor = max(state.floor, entry.position) }
        state.targets.removeFirst(overflow)
    }
}

extension ReplyAudioQueue {
    func enqueue(_ ticket: LocalReplyAudioTicket, connection: UUID?, target: String,
                 publishing: Bool = false, terminal: Bool = false, checking: Bool = false,
                 _ send: () -> Bool) -> Outcome {
        withPrunedState { state in
            guard ticket.epoch == state.epoch,
                  let index = state.jobs.firstIndex(where: { $0.position == ticket.position }) else {
                return .expired
            }
            if state.jobs[index].terminalOnly && !terminal { return .terminalOnly }
            let streaming = state.jobs[index].streaming
            let boundCheck = checking && state.jobs[index].destination != nil
            // A check must not retire B's reservation because A stopped their shared target.
            // Resolve the recipient before applying its connection cutoff; target tombstones remain
            // publication policy and cannot turn a read-only check into request-authority revocation.
            let destination = connection ?? (boundCheck ? state.jobs[index].destination : nil)
            guard ticket.position > (destination.flatMap { state.stops[$0] } ?? 0),
                  boundCheck || ticket.position > state.floor
                    && (streaming || ticket.position > state.unpublishedFloor
                        && ticket.position > (state.targets.last { $0.key == target }?.position ?? 0)) else {
                return .stopped
            }
            if !streaming, !boundCheck, Self.covered(state.jobs[index], target: target, in: state) {
                if budgetEnded(at: index, in: &state) { return .waitBudget }
                beginBarrier(at: index, in: &state)
                return .pending
            }
            // Transport handoff only: Network never waits for completion or calls the router on this stack.
            let sent = send()
            if publishing, sent, let index = state.jobs.firstIndex(where: { $0.position == ticket.position }) {
                state.jobs[index].streaming = true
                state.jobs[index].budgetTask?.cancel()
                state.jobs[index].budgetTask = nil
            }
            return .sent(sent)
        }
    }
}

extension ReplyAudioQueue {
    /// Association fills an issued reservation; absent records are permanently invalid in this epoch.
    func associate(_ ticket: LocalReplyAudioTicket, frame: Frame) {
        withPrunedState { state in
            guard ticket.epoch == state.epoch,
                  let index = state.jobs.firstIndex(where: { $0.position == ticket.position }),
                  state.jobs[index].reply == nil,
                  let reply = HostSession.replyID(frame), let target = frame.target else { return }
            state.jobs[index].reply = reply
            state.jobs[index].target = target
            state.jobs[index].stream = Self.audioStream(frame)
        }
    }
    func deliveredText(_ reply: UUID, to connection: UUID) {
        state.withLock { state in
            for index in state.jobs.indices where state.jobs[index].reply == reply {
                state.jobs[index].destination = connection
            }
        }
    }
    fileprivate func hasBoundDestination(_ ticket: LocalReplyAudioTicket) -> Bool {
        state.withLock { state in
            ticket.epoch == state.epoch && state.jobs.contains {
                $0.position == ticket.position && $0.destination != nil
            }
        }
    }
    func finish(_ ticket: LocalReplyAudioTicket) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard ticket.epoch == state.epoch else { return [] }
            if let index = state.jobs.firstIndex(where: { $0.position == ticket.position }) {
                state.jobs[index].budgetTask?.cancel()
                state.jobs.remove(at: index)
            }
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume() }
    }
    func release(_ ticket: LocalReplyAudioTicket) {
        guard withPrunedState({ state in
            ticket.epoch == state.epoch && state.jobs.contains {
                $0.position == ticket.position && $0.releaseKey == ticket.releaseKey
            }
        }) else { return }
        finish(ticket)
    }
    func admitted(_ ticket: LocalReplyAudioTicket) {
        state.withLock { state in
            guard let index = state.jobs.firstIndex(where: { $0.position == ticket.position }) else { return }
            state.jobs[index].barrierDeadline = nil
            state.jobs[index].budgetExpired = false
            state.jobs[index].budgetTask?.cancel()
            state.jobs[index].budgetTask = nil
        }
    }
    func allowRecovery(_ ticket: LocalReplyAudioTicket) -> Bool {
        withPrunedState { state in
            guard let index = state.jobs.firstIndex(where: { $0.position == ticket.position }),
                  state.jobs[index].streaming else { return false }
            state.jobs[index].terminalOnly = true
            return true
        }
    }
    private static func covered(_ job: Job, target: String?, in state: State) -> Bool {
        state.pending.values.contains {
            $0.position >= job.position && (!$0.associationsCaptured
                || (target.map($0.targets.contains) ?? true) || job.destination == $0.connection)
        }
    }
    func firstSkip(_ ticket: LocalReplyAudioTicket) -> Bool {
        state.withLock { state in
            guard !state.skipped.contains(ticket.position) else { return false }
            state.skipped.append(ticket.position)
            state.skipped.removeFirst(max(0, state.skipped.count - 256))
            return true
        }
    }
    func register(_ connection: UUID) { state.withLock { _ = $0.connections.insert(connection) } }
    func forget(_ connection: UUID) {
        state.withLock {
            $0.stops[connection] = nil; $0.selections[connection] = nil; $0.connections.remove(connection)
        }
    }
    func issued(_ ticket: LocalReplyAudioTicket) -> Bool {
        state.withLock { state in
            guard ticket.epoch == state.epoch, ticket.position > 0, ticket.position <= state.position,
                  let key = ticket.releaseKey else { return false }
            // Retired tickets still report expiry; a live reservation requires its issuing capability.
            return state.jobs.first { $0.position == ticket.position }.map { $0.releaseKey == key } ?? true
        }
    }
    private static func audioStream(_ frame: Frame?) -> UUID? {
        guard let frame, case .audio(let audio) = frame.payload else { return nil }
        return audio.streamID
    }
    func recoveryTerminal(_ ticket: LocalReplyAudioTicket, frame: Frame) -> Bool {
        guard case .audio(let audio) = frame.payload, audio.isFinal, audio.bytes == Data([0, 0]) else { return false }
        return state.withLock { state in
            state.jobs.contains { $0.position == ticket.position && $0.reply == audio.reply?.id
                && $0.target == frame.target && $0.stream == audio.streamID }
        }
    }
    func valid(_ ticket: LocalReplyAudioTicket) -> Bool {
        withPrunedState { state in
            return ticket.epoch == state.epoch && state.jobs.contains { $0.position == ticket.position }
        }
    }

    struct Reservation: Sendable {
        let ticket: LocalReplyAudioTicket
        let queue: ReplyAudioQueue
        let connection: UUID

        func isCurrent() -> Bool { performIfCurrent { true } }
        func performIfCurrent(_ commit: () -> Bool) -> Bool {
            queue.withPrunedState { state in
                guard state.connections.contains(connection), ticket.epoch == state.epoch,
                      state.jobs.contains(where: { $0.position == ticket.position }) else {
                    return false
                }
                return commit()
            }
        }
    }

    /// Capture resource lifetime only. The connection request gate handles stops independently of ticket marks.
    func reservationAuthority(for reply: UUID, connection: UUID) -> Reservation? {
        withPrunedState { state in
            guard let job = state.jobs.first(where: { $0.reply == reply }) else { return nil }
            let ticket = LocalReplyAudioTicket(epoch: state.epoch, position: job.position, releaseKey: job.releaseKey)
            return Reservation(ticket: ticket, queue: self, connection: connection)
        }
    }

    func repliesIssued(after stop: Stop) -> Set<UUID> {
        state.withLock { state in
            Set(state.jobs.filter { $0.position > stop.position }.compactMap(\.reply))
        }
    }

    private static func destinationTargets(_ connection: UUID, in state: State) -> Set<String> {
        Set(state.jobs.filter { $0.destination == connection }.compactMap(\.target))
    }
    /// Freeze the first session association snapshot, including one taken just before selection retirement.
    /// Later selections cannot widen an already captured stop to their unrelated targets.
    func captureTargets(_ targets: Set<String>, through stop: Stop) -> Set<String> {
        state.withLock { state in
            guard var pending = state.pending[stop.id] else { return stop.targets }
            if !pending.associationsCaptured {
                pending.targets.formUnion(targets)
                pending.associationsCaptured = true
                state.pending[stop.id] = pending
            }
            return pending.targets
        }
    }

    /// Called synchronously before the session clears request owners or changes its selection generation.
    /// Each pending acceptance keeps its own cutoff and its first retiring association snapshot.
    func selectionWillChange(_ connection: UUID, retiring targets: Set<String>, to selection: AmbientSelection) {
        state.withLock { state in
            guard state.connections.contains(connection) else { return }
            for id in Array(state.pending.keys) {
                guard var stop = state.pending[id], stop.connection == connection else { continue }
                if !stop.associationsCaptured {
                    stop.targets.formUnion(targets)
                    stop.associationsCaptured = true
                    state.pending[id] = stop
                }
                Self.mark(connection, targets: stop.targets, through: stop.position, in: &state)
            }
            state.selections[connection] = selection
        }
    }

    /// A failed snapshot cuts known associations and unpublished jobs only. Other devices' streams keep flowing.
    func resolve(_ stop: Stop, targets: Set<String>?) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard let pending = state.pending.removeValue(forKey: stop.id) else { return [] }
            let known = pending.targets.union(pending.associationsCaptured ? [] : (targets ?? []))
            Self.mark(pending.connection, targets: known, through: pending.position, in: &state)
            if !pending.associationsCaptured && (targets == nil || !state.connections.contains(pending.connection)) {
                state.unpublishedFloor = max(state.unpublishedFloor, pending.position)
            }
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume() }
    }

    /// The first barrier owns the whole budget, including routing-to-final-enqueue retries.
    private func beginBarrier(at index: Int, in state: inout State) {
        guard state.jobs[index].barrierDeadline == nil else { return }
        let deadline = now().advanced(by: Self.stopResolutionDeadline)
        let position = state.jobs[index].position
        state.jobs[index].barrierDeadline = deadline
        let sleepUntil = sleepUntil
        state.jobs[index].budgetTask = Task { [weak self] in
            do { try await sleepUntil(deadline) } catch { return }
            self?.expireBarrier(position)
        }
    }
    private func budgetEnded(at index: Int, in state: inout State) -> Bool {
        if let deadline = state.jobs[index].barrierDeadline, now() >= deadline {
            state.jobs[index].budgetExpired = true
        }
        return state.jobs[index].budgetExpired
    }
    private func expireBarrier(_ position: UInt64) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard let index = state.jobs.firstIndex(where: { $0.position == position }),
                  !state.jobs[index].streaming, budgetEnded(at: index, in: &state) else { return [] }
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume() }
    }
    private func mustWait(_ ticket: LocalReplyAudioTicket, in state: inout State) -> Bool {
        guard ticket.epoch == state.epoch,
              let index = state.jobs.firstIndex(where: { $0.position == ticket.position }),
              !state.jobs[index].streaming, !budgetEnded(at: index, in: &state),
              ticket.position > max(state.floor, state.unpublishedFloor),
              Self.covered(state.jobs[index], target: state.jobs[index].target, in: state) else { return false }
        beginBarrier(at: index, in: &state)
        return true
    }
    /// No actor or cooperative thread is blocked. Register and recheck under the acceptance lock.
    func waitForStops(_ ticket: LocalReplyAudioTicket) async throws {
        while true {
            try Task.checkCancellation()
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let waiting = withPrunedState { state in
                        guard !Task.isCancelled, mustWait(ticket, in: &state) else { return false }
                        state.waiters[id] = continuation
                        return true
                    }
                    if waiting { ReplyAudioEnqueueTesting.waiting?() } else { continuation.resume() }
                }
            } onCancel: {
                self.release(ticket)
            }
            try Task.checkCancellation()
            if withPrunedState({ !mustWait(ticket, in: &$0) }) { return }
        }
    }
}

private final class ReplyAudioAdmission: Sendable {
    let queue: ReplyAudioQueue
    let ticket: LocalReplyAudioTicket
    let probe: Bool
    let correlated: Bool
    let target: String
    let terminal: Bool
    let skipped = Mutex<String?>(nil)
    let pending = Mutex(false)
    let recovering = Mutex(false)
    init(queue: ReplyAudioQueue, ticket: LocalReplyAudioTicket, probe: Bool, correlated: Bool,
         target: String, terminal: Bool) {
        self.queue = queue; self.ticket = ticket; self.probe = probe; self.correlated = correlated
        self.target = target; self.terminal = terminal
    }
    var checksRequest: Bool { probe && correlated && queue.hasBoundDestination(ticket) }
    func enqueue(connection: UUID?, publishing: Bool = false, _ send: () -> Bool) -> Bool {
        switch queue.enqueue(ticket, connection: connection, target: target,
                             publishing: publishing, terminal: terminal, checking: probe && correlated, send) {
        case .pending:
            pending.withLock { $0 = true }
            return false
        case .stopped:
            skipped.withLock { $0 = "stopped" }
            return false
        case .waitBudget:
            skipped.withLock { $0 = "wait_budget" }
            return false
        case .terminalOnly:
            skipped.withLock { $0 = "terminal_only" }
            return false
        case .expired:
            skipped.withLock { $0 = "expired" }
            return false
        case .sent(let result):
            if publishing, !result, queue.allowRecovery(ticket) { recovering.withLock { $0 = true } }
            return result
        }
    }
}
/// A continuation barrier for deterministic final-enqueue tests; absent in production.
enum ReplyAudioEnqueueTesting {
    @TaskLocal static var rejectTransport = false
    @TaskLocal static var clock: (@Sendable () -> ContinuousClock.Instant)?
    @TaskLocal static var budgetSleep: (@Sendable (ContinuousClock.Instant) async throws -> Void)?
    @TaskLocal static var afterPrivacyDecision: (@Sendable () async -> Void)?
    @TaskLocal static var waiting: (@Sendable () -> Void)?
    @TaskLocal static var waitingForControl: (@Sendable () -> Void)?
    @TaskLocal static var beforeStopSession: (@Sendable () async -> Void)?
    @TaskLocal static var afterStopSend: (@Sendable () async -> Void)?
    @TaskLocal static var beforeStopSnapshot: (@Sendable () async -> Void)?
    @TaskLocal static var stopTimeout: (@Sendable () async -> Void)?
    @TaskLocal static var beforeEnqueue: (@Sendable () async -> Void)?
}

private enum ReplyAudioScope {
    @TaskLocal static var admission: ReplyAudioAdmission?
}
private enum ReplyAudioProbe: Error { case admitted, stopped }

/// The synchronous enqueue callback takes this gate at its final transport commit, after its other locks.
typealias ReplyTransportCommit = (() -> Bool) -> Bool

/// Revocable task lifetime only; it never replaces host policy or binding authority.
final class TaskProgressOutputFence: Sendable {
    private let open = Mutex(true)
    func close() { open.withLock { $0 = false } }
    var isOpen: Bool { open.withLock { $0 } }
    func perform(_ operation: () -> Bool) -> Bool { open.withLock { $0 && operation() } }
}

struct TaskProgressPublicationAuthority: Sendable {
    let generation: TargetPolicyGeneration
    let binding: String
    var taskFence: TaskProgressOutputFence?
    var isCurrent: Bool { generation.performIfCurrent { taskFence?.isOpen ?? true } == true }
    func perform(_ operation: () -> Bool) -> Bool {
        generation.performIfCurrent { taskFence?.perform(operation) ?? operation() } == true
    }
}

enum TaskProgressPublicationScope {
    @TaskLocal static var authority: TaskProgressPublicationAuthority?
}

enum ReplyPublicationStatus: Equatable, Sendable {
    case absent, pending, ready
}

/// Echo bookkeeping follows possible playback; routing receipts require confirmed delivery.
enum ReplyFrameDelivery<Receipt: Sendable>: Sendable {
    case delivered(Receipt)
    case abandoned
    case refused
    /// Refused by the privacy reply hold (#913): nothing was enqueued.
    case held

    var isHeld: Bool { if case .held = self { true } else { false } }
}

/// Connections in privacy mode (#735 S-2c, internally duck): the agent's replies to them are refused from the moment
/// the host takes privacy until it confirms the exit. Set synchronously, under the router's lock, by the entry itself,
/// and checked inside each reply's final enqueue, under its own lock (`unlessHeld`), so no frame is enqueued once the
/// entry has set it. Released on the router's serial notice queue after the entry's drop of pending replies has run
/// (or at once when the connection ends). Of the host's own clips, only "Nothing was sent." and the acknowledgement
/// pass it (#913), each clip whole under one check; the privacy clips (on, off, status) and the other confirmations
/// never consult it.
final class PrivateReplyHold: Sendable {
    typealias EntryObserver = @Sendable (UInt64) -> Void
    private struct State {
        var held: Set<UUID> = []
        var entries: UInt64 = 0
        var observer: EntryObserver?
    }
    private let held = Mutex(State())

    func set(_ on: Bool, connection: UUID) {
        let notice = held.withLock { value -> (EntryObserver, UInt64)? in
            if on {
                value.entries &+= 1; value.held.insert(connection)
                return value.observer.map { ($0, value.entries) }
            }
            value.held.remove(connection)
            return nil
        }
        // The callback schedules actor work only. Never call back while holding this lock or wait for transport.
        if let (observer, revision) = notice { observer(revision) }
    }

    func observeEntries(_ observer: @escaping EntryObserver) { held.withLock { $0.observer = observer } }

    /// A privacy entry cannot be hidden by an on/off pair between listener actor turns.
    var entryRevision: UInt64 { held.withLock { $0.entries } }
    var anyHeld: Bool { held.withLock { !$0.held.isEmpty } }

    func unlessAnyHeld(expectedRevision: UInt64? = nil, _ enqueue: () -> Bool) -> Bool {
        held.withLock { state in
            state.held.isEmpty && (expectedRevision == nil || expectedRevision == state.entries) && enqueue()
        }
    }

    func holds(_ connection: UUID) -> Bool { held.withLock { $0.held.contains(connection) } }

    /// Runs `enqueue` unless `connection` is held, under the lock `set` takes (#913), so an entry lands wholly before
    /// or wholly after it; false, without running it, when held. `enqueue` only hands frames to the transport
    /// (`NWConnection.send`, which returns at once) and never waits for their completion, so a privacy entry never
    /// waits behind a slow socket; nor does it take the router's lock, which `set` is called under.
    func unlessHeld(_ connection: UUID, _ enqueue: () -> Bool) -> Bool {
        held.withLock { $0.held.contains(connection) ? false : enqueue() }
    }
}

/// A host-minted request belongs to this HostSession only. Neither device names nor wire UUIDs create it.
struct HostReplyRequest {
    static let capacity = 64
    static let lifetime: Duration = .seconds(120)
    /// A committed provider-owned turn (#430) answers for as long as it runs: Codex or a dot can take many minutes. The
    /// bound only stops a record whose end was never reported from living for ever; ending the turn starts `lifetime`.
    static let providerTurnBound: Duration = .seconds(6 * 3_600)
    /// #467: once a request's reply is flowing, it stays current while accepted frames keep coming, each within
    /// `streamIdleGap` of the last, for at most `streamCap` from the first. A paced reply sends a frame every second
    /// or so; a stalled or abandoned one goes quiet and expires. The cap matches the reply CLI's 35-minute job bound
    /// (30 minutes of audio). Only frames this request accepted count, never refused ones.
    static let streamIdleGap: Duration = .seconds(60)
    static let streamCap: Duration = .seconds(35 * 60)
    /// #430: a committed request whose answer has not started stays answerable this long, so an agent that works
    /// for more than `lifetime` before replying still reaches the device that asked. Every other check is unchanged:
    /// the same connection (this session), the same selection generation, the same binding and a current permit.
    /// Once its first frame is accepted, the streaming rules apply instead.
    static let lateAnswerBound: Duration = .seconds(30 * 60)
    /// 3,000 paced frames (the CLI's limit for 30 minutes) plus the text and the terminal marker, with margin.
    static let frameLimit = 3_072
    let admissionPosition = ReplyConnectionStopGate.mint()
    let context: ProviderTurnContext
    let generation: UUID
    let createdAt: ContinuousClock.Instant
    let policyPermit: ReplyPublicationPermit
    /// The adapter's cooperative binding gate. Nil only for a host-minted ambient reference on a legacy adapter
    /// (#230), which no adapter can lease: its binding is re-read from the listing before every enqueue instead
    /// (`unleasedBindingIsCurrent`), a snapshot rather than a gate.
    let bindingLease: ProviderReplyBindingLease?
    var committed = false
    var descriptor: ReplyDescriptor?
    var queuedAudioAuthority: ReplyAudioQueue.Reservation?
    var textDelivered = false
    var audioSequence = 0
    var audioFinished = false
    /// Retirement belongs to the request, beyond the bounded reply-ID stop ledgers.
    var audioStopped = false
    var frames: Set<UUID> = []
    /// Minted on a session whose provider turn ends are reported (#430); otherwise the ordinary lifetime applies.
    var awaitsTurnEnd = false
    /// When the provider reported the turn finished, interrupted or failed (#430); its final frames get `lifetime`.
    var providerTurnEndedAt: ContinuousClock.Instant?
    /// When this request first and last accepted a frame that was enqueued (#467).
    var firstFrameAt: ContinuousClock.Instant?
    var lastFrameAt: ContinuousClock.Instant?

    /// Only a leased (provider-owned) request whose handoff committed, on a session that hears its turn end, outlives
    /// `lifetime`, and only while that turn runs; its binding lease and policy permit are still re-checked on every
    /// use (`withAuthority`).
    var isProviderTurn: Bool { committed && bindingLease != nil && awaitsTurnEnd }

    func isCurrent(at timestamp: ContinuousClock.Instant) -> Bool {
        let elapsed = createdAt.duration(to: timestamp)
        guard elapsed >= .zero else { return false }
        guard isProviderTurn else {
            return elapsed < Self.lifetime || isStreaming(at: timestamp) || awaitsLateAnswer(elapsed: elapsed)
        }
        if let ended = providerTurnEndedAt { return ended.duration(to: timestamp) < Self.lifetime }
        return elapsed < Self.providerTurnBound
    }

    /// Committed, nothing accepted yet, and inside the late-answer bound (#430).
    private func awaitsLateAnswer(elapsed: Duration) -> Bool {
        committed && firstFrameAt == nil && elapsed < Self.lateAnswerBound
    }

    /// Past the ordinary lifetime with no answer started: held only by the late-answer bound (#430). Such a record
    /// gives up its capacity slot to a new request rather than refusing it.
    func isLate(at timestamp: ContinuousClock.Instant) -> Bool {
        !isProviderTurn && firstFrameAt == nil && createdAt.duration(to: timestamp) >= Self.lifetime
    }

    /// A flowing reply (#467): its last accepted frame is recent and its first is within the cap.
    private func isStreaming(at timestamp: ContinuousClock.Instant) -> Bool {
        guard let firstFrameAt, let lastFrameAt else { return false }
        let idle = lastFrameAt.duration(to: timestamp), streaming = firstFrameAt.duration(to: timestamp)
        return idle >= .zero && idle < Self.streamIdleGap && streaming < Self.streamCap
    }

    /// Only after the frame was enqueued under the authority gates; a refused frame never reaches this.
    mutating func recordEnqueuedFrame(at timestamp: ContinuousClock.Instant) {
        if firstFrameAt == nil { firstFrameAt = timestamp }
        lastFrameAt = timestamp
    }

    /// Keep these exact admission tickets: revocation followed by restoration cannot revive a request.
    func withAuthority<Result>(_ operation: () -> Result) -> Result? {
        guard let result = policyPermit.performIfCurrent({ () -> Result? in
            guard let bindingLease else { return operation() }
            return bindingLease.performIfCurrent(operation)
        }) else { return nil }
        return result
    }

    mutating func accept(_ frame: Frame, descriptor reply: ReplyDescriptor) -> Bool {
        guard frames.count < Self.frameLimit, !frames.contains(frame.id),
              descriptor == nil || descriptor == reply else { return false }
        switch frame.payload {
        case .text(let text):
            guard text.isFinal, !textDelivered else { return false }
            textDelivered = true
        case .audio(let audio):
            guard !audioStopped, !audioFinished, audio.streamID == reply.audioStreamID, audio.streamID != nil,
                  audio.sequence == audioSequence else { return false }
            audioSequence += 1
            audioFinished = audio.isFinal
        default: return false
        }
        descriptor = reply
        frames.insert(frame.id)
        return true
    }
}

/// #370: per target, the connection that most recently sent it admitted input, by ambient dispatch or a phone's own
/// final text frame, recorded only after a delivered handoff. Host-side only: no client field, device name or reply
/// reference can write it. An entry is bound to its connection and that connection's selection generation, and it
/// routes a request-less reply for `lifetime` (10 minutes, long enough for a reply to a long task, short enough that a
/// device left selecting the target does not keep the answers indefinitely). Replies are pinned to the device that
/// received their first frame, so one reply never splits across devices.
final class LastInputLedger: Sendable {
    struct Entry: Equatable, Sendable {
        let connection: UUID
        let generation: UUID
        let at: ContinuousClock.Instant
    }

    static let lifetime: Duration = .seconds(600)
    static let targetLimit = 256
    static let pinLimit = 64

    private struct Pin {
        let reply: UUID
        let target: String
        let entry: Entry
    }

    private struct State {
        var latest: [String: Entry] = [:]
        var pins: [Pin] = []
        var routed: [UUID] = []
        var flights: [UUID: [UUID: String]] = [:]
    }

    private let state = Mutex(State())

    func record(_ entry: Entry, for target: String) {
        state.withLock { state in
            state.latest[target] = entry
            guard state.latest.count > Self.targetLimit,
                  let oldest = state.latest.min(by: { $0.value.at < $1.value.at })?.key else { return }
            state.latest[oldest] = nil
        }
    }

    func trackFlights(_ replies: [UUID], frame: Frame, connection: UUID) {
        state.withLock { state in
            var flights = state.flights[connection] ?? [:]
            if let reply = HostSession.replyID(frame), let target = frame.target { flights[reply] = target }
            state.flights[connection] = flights.filter { replies.contains($0.key) }
        }
    }

    func targets(on connection: UUID, inFlight: [UUID]) -> Set<String> {
        state.withLock { state in
            Set(state.pins.filter { $0.entry.connection == connection }.map(\.target))
                .union(state.flights[connection]?.filter { inFlight.contains($0.key) }.values.map { $0 } ?? [])
        }
    }

    func latest(for target: String) -> Entry? { state.withLock { $0.latest[target] } }

    /// The caller owns the receiving HostSession actor turn; its own input cannot invert transport/ledger locks.
    /// Do not await or re-enter the ledger. Another device's input cannot change the audience during enqueue.
    func withLatest(for target: String, enqueue: (Entry?) -> Bool) -> Bool {
        state.withLock { enqueue($0.latest[target]) }
    }

    func pinned(_ reply: UUID, target: String) -> Entry? {
        state.withLock { $0.pins.last(where: { $0.reply == reply && $0.target == target })?.entry }
    }

    func pin(_ reply: UUID, target: String, to entry: Entry) {
        state.withLock { state in
            guard !state.pins.contains(where: { $0.reply == reply && $0.target == target }) else { return }
            state.pins.append(Pin(reply: reply, target: target, entry: entry))
            state.pins.removeFirst(max(0, state.pins.count - Self.pinLimit))
        }
    }

    /// True the first time a reply is routed (bounded like the pins), so its path is logged once per reply.
    func firstRoute(of reply: UUID) -> Bool {
        state.withLock { state in
            guard !state.routed.contains(reply) else { return false }
            state.routed.append(reply)
            state.routed.removeFirst(max(0, state.routed.count - Self.pinLimit))
            return true
        }
    }

    /// A departed connection is no target's last input device. Its pins stay (bounded), so the rest of a reply that
    /// started there is refused rather than moved to another device.
    func forget(connection: UUID) {
        state.withLock { state in
            state.latest = state.latest.filter { $0.value.connection != connection }
            state.flights[connection] = nil
        }
    }
}

/// Which connection a request-less reply is restricted to (#370): the target's last input device, or the device
/// that received the reply's first frame (`pinned`, which outlives the input lifetime but not the selection).
struct LastInputRoute: Sendable {
    let entry: LastInputLedger.Entry
    let pinned: Bool
}

extension HostSession {
    func attachLastInput(
        _ ledger: LastInputLedger, recordStoppedReply: @escaping @Sendable (UUID) -> Void = { _ in },
        replyEvent: @escaping @Sendable (WebSocketListenerEvent) -> Void = { _ in }
    ) {
        lastInputLedger = ledger
        self.recordStoppedReply = recordStoppedReply
        self.replyEvent = replyEvent
    }

    /// The route still names this connection on the same selection, which still covers `target` (a voice-routed
    /// request's route counts, #636), and an unpinned route is current.
    private func holds(_ route: LastInputRoute, target: String) -> Bool {
        guard case .ready = state, route.entry.connection == connectionID,
              route.entry.generation == selectionGeneration, covers(target) else { return false }
        guard !route.pinned else { return true }
        let elapsed = route.entry.at.duration(to: requestClock())
        return elapsed >= .zero && elapsed < LastInputLedger.lifetime
    }

    /// The provider reported this turn finished, interrupted or failed (#430): its reply keeps `lifetime` for the final
    /// frames, then the record is pruned and its capacity slot freed. An unknown, already-ended or mismatched turn is
    /// ignored, and an expired record is pruned rather than revived by a late report.
    func providerTurnEnded(_ context: ProviderTurnContext) {
        guard var request = replyRequests[context.id], request.context == context,
              request.providerTurnEndedAt == nil else { return }
        let now = requestClock()
        guard request.isCurrent(at: now) else {
            replyRequests[context.id] = nil
            return
        }
        request.providerTurnEndedAt = now
        replyRequests[context.id] = request
    }

    func pruneReplyRequests() {
        let timestamp = requestClock()
        replyRequests = replyRequests.filter {
            $0.value.isCurrent(at: timestamp) && $0.value.withAuthority { true } == true
        }
    }

    /// At capacity, a request held only by the late-answer bound (#430) yields its slot, oldest first: before that
    /// bound existed it would already have expired. A running provider turn or a flowing reply is never evicted.
    /// The evicted record is kept for `admitting` until its handoff commits or is refused (#723).
    func evictOldestLateRequest(admitting: UUID) {
        let now = requestClock()
        guard let (oldest, record) = replyRequests.filter({ $0.value.isLate(at: now) })
            .min(by: { $0.value.createdAt < $1.value.createdAt }) else { return }
        replyRequests[oldest] = nil
        evictedForHandoff[admitting] = (oldest, record)
    }

    /// Drops a request refused before it committed and gives back the late record its admission evicted (#723),
    /// only while that record is still on this selection, still current and its slot is free. The restored record
    /// keeps its own permit and lease, re-checked on every frame as before.
    func dropUncommitted(_ id: UUID) {
        replyRequests[id] = nil
        // A closed session keeps its generation, so readiness is checked as well (key review on #731).
        guard let evicted = evictedForHandoff.removeValue(forKey: id), case .ready = state,
              replyRequests[evicted.id] == nil,
              evicted.request.generation == selectionGeneration, evicted.request.isCurrent(at: requestClock()),
              replyRequests.count < HostReplyRequest.capacity else { return }
        replyRequests[evicted.id] = evicted.request
    }

    /// For the route audit only (#430): the frame answers a request past its ordinary lifetime. Not authority.
    func answersLate(_ frame: Frame) -> Bool {
        guard let requestID = replyDescriptor(frame)?.requestID, let request = replyRequests[requestID] else {
            return false
        }
        return request.isLate(at: requestClock())
    }

    /// A side-effect-free admission snapshot, not publication authority. Media is checked on a copy;
    /// actual enqueue must repeat the recipient/media checks under the retained authority gates.
    func replyPublicationStatus(_ frame: Frame) -> ReplyPublicationStatus {
        guard let (_, request) = replyCandidate(frame) else { return .absent }
        return request.withAuthority {
            guard !Task.isCancelled, request.isCurrent(at: requestClock()) else { return .absent }
            return request.committed ? .ready : .pending
        } ?? .absent
    }

    /// Refusal classification only: a cutoff-fenced request never regains publication authority.
    fileprivate func hasStoppedReplyCandidate(_ frame: Frame) -> Bool {
        guard let (_, request) = replyCandidate(frame, checkingStop: false), request.committed,
              !ReplyConnectionStopGate.permits(request) else { return false }
        return request.withAuthority { request.isCurrent(at: requestClock()) } == true
    }

    private func replyDescriptor(_ frame: Frame) -> ReplyDescriptor? {
        switch frame.payload {
        case .text(let text): text.reply
        case .audio(let audio): audio.reply
        default: nil
        }
    }

    func bindQueuedReplyAuthority(_ frame: Frame, queue: ReplyAudioQueue) {
        guard case .text = frame.payload, let reply = replyDescriptor(frame), let id = reply.requestID,
              var request = replyRequests[id], request.queuedAudioAuthority == nil else { return }
        request.queuedAudioAuthority = queue.reservationAuthority(for: reply.id, connection: connectionID)
        replyRequests[id] = request
    }

    private func queueAuthorityIsCurrent(_ id: UUID, at now: ContinuousClock.Instant) -> Bool {
        guard queuedReplyDeadlines[id].map({ now < $0 }) != false else { return false }
        let authority = replyRequests[id]?.queuedAudioAuthority
        // The same ticket is checked under the final enqueue lock, preserving its precise skip reason.
        if let admission = ReplyAudioScope.admission, admission.ticket == authority?.ticket { return true }
        return authority?.isCurrent() != false
    }

    private func replyCandidate(_ frame: Frame, checkingStop: Bool = true) -> (UUID, HostReplyRequest)? {
        // Queue and request lifetime belong to one candidate snapshot; enqueue rechecks both.
        let now = requestClock()
        guard !Task.isCancelled, let reply = replyDescriptor(frame), let requestID = reply.requestID,
              !stoppedReplies.contains(reply.id),
              queueAuthorityIsCurrent(requestID, at: now) else { return nil }
        guard case .ready(let version) = state, frame.version == version,
              var request = replyRequests[requestID], !checkingStop || ReplyConnectionStopGate.permits(request),
              request.isCurrent(at: now),
              request.generation == selectionGeneration, frame.target.map(covers) == true,
              request.context.connectionID == connectionID,
              frame.target == request.context.binding.targetID,
              request.accept(frame, descriptor: reply) else { return nil }
        return (requestID, request)
    }

    /// Pending/failed, legacy, stale and other-connection requests never acquire recipient authority.
    /// Enqueue synchronously calls `commit` around transport submission, after privacy gates; neither may escape.
    func enqueueHostReply(_ frame: Frame, enqueue: @Sendable (ReplyTransportCommit) -> Bool) -> Bool {
        pruneReplyRequests()
        guard let (requestID, request) = replyCandidate(frame), request.committed else { return false }
        // Policy, cooperative binding, recipient/media state and actual network submission share one
        // no-await commit. Recheck expiry after waiting for the gates; completion is awaited outside them.
        guard request.withAuthority({
            let now = requestClock()
            guard !Task.isCancelled, queueAuthorityIsCurrent(requestID, at: now),
                  request.isCurrent(at: now), enqueue({ commitQueuedReply(request, enqueue: $0) }) else {
                return false
            }
            var delivered = request
            delivered.recordEnqueuedFrame(at: requestClock())
            replyRequests[requestID] = delivered
            noteReplyDelivered(frame)
            return true
        }) == true else {
            if ReplyStopScope.retry?.isBlocked == true { return false }
            if let admission = ReplyAudioScope.admission,
               admission.skipped.withLock({ $0 != nil }) || admission.pending.withLock({ $0 })
                || admission.recovering.withLock({ $0 }) { return false }
            replyRequests[requestID] = nil
            return false
        }
        return true
    }

    private func commitQueuedReply(_ request: HostReplyRequest, enqueue: () -> Bool) -> Bool {
        func send(_ submit: () -> Bool) -> Bool {
            ReplyConnectionStopGate.commit(request) {
                let now = requestClock()
                guard !Task.isCancelled, request.isCurrent(at: now),
                      queuedReplyDeadlines[request.context.id].map({ now < $0 }) != false else { return false }
                return submit()
            }
        }
        guard let authority = request.queuedAudioAuthority else { return send(enqueue) }
        // Ticketed publication already commits under this queue's mutex; never acquire it recursively.
        if let admission = ReplyAudioScope.admission {
            return admission.ticket == authority.ticket && send(enqueue)
        }
        return authority.performIfCurrent { send(enqueue) }
    }

    /// An unleased ambient record (#230) has no cooperative binding gate, so its target's listing is re-read before
    /// each enqueue: a rebound, vanished or dead target refuses and drops the record. This is a snapshot one actor
    /// hop from the enqueue, not a lease. A leased record, or none at all, is left to `enqueueHostReply`.
    func unleasedBindingIsCurrent(_ frame: Frame) async -> Bool {
        guard let requestID = replyDescriptor(frame)?.requestID, let request = replyRequests[requestID],
              request.bindingLease == nil else { return true }
        let binding = request.context.binding
        let listing = try? await host.registry.listing()
        guard listing?.contains(where: {
            $0.info.id == binding.targetID && $0.info.alive && $0.binding == binding.sessionID
        }) == true else {
            if replyRequests[requestID]?.context == request.context { replyRequests[requestID] = nil }
            return false
        }
        return true
    }

    /// Side-effect-free single-terminal fallback snapshot (#188): a request-less reply, live selection of
    /// its target and a currently issuable host permit (policy binding, tier, policy health, lockdown).
    /// No ticket is retained from it.
    /// A `lastInput` route (#370) additionally restricts the reply to that exact connection and selection.
    func admitsRequestlessReply(_ frame: Frame, lastInput: LastInputRoute? = nil) async -> Bool {
        guard selectsRequestlessReplyTarget(frame, lastInput: lastInput),
              await requestlessReplyPermit(frame) != nil else { return false }
        return selectsRequestlessReplyTarget(frame, lastInput: lastInput)
    }

    /// Any explicit request reference, owned or not, stays on the correlated path. Only the plain
    /// `haild reply --say` shape may fall back, so a stale reference can never reach another connection. A voice
    /// route the selection covers (#636) counts only with a last-input route: the single-selector rule stays exact.
    private func selectsRequestlessReplyTarget(_ frame: Frame, lastInput: LastInputRoute?) -> Bool {
        guard !Task.isCancelled, case .ready(let version) = state, frame.version == version,
              let reply = replyDescriptor(frame), reply.requestID == nil, !stoppedReplies.contains(reply.id),
              let target = frame.target, target == selectedTarget || (lastInput != nil && covers(target)) else {
            return false
        }
        return lastInput.map { holds($0, target: target) } ?? true
    }

    /// Policy, exact binding, tier and lockdown are re-read from the host for every fallback attempt.
    /// There is no retained request ticket, cooperative lease or media pinning for a request-less reply.
    private func requestlessReplyPermit(_ frame: Frame) async -> ReplyPublicationPermit? {
        guard let target = frame.target, let listing = try? await host.registry.listing(),
              let listed = listing.first(where: { $0.info.id == target }), let binding = listed.binding,
              listed.info.alive, let sessionBinding = try? ProviderSessionBinding(
                hostID: hostName, providerID: listed.info.kind, targetID: target, sessionID: binding
              ) else { return nil }
        return await host.replyPublicationPermit(for: sessionBinding)
    }

    func enqueueRequestlessReply(_ frame: Frame, enqueue: @Sendable () -> Bool) async -> Bool {
        await enqueueRoutedReply(frame, enqueue: enqueue) != nil
    }

    /// A host clip's frames, one reply to one target (#913), enqueued in one step: each still selected and the host
    /// permit current, then `enqueue` hands them all over at once. False when it enqueued none, or not all.
    func enqueueRequestlessClip(_ frames: [Frame], enqueue: @Sendable () -> Bool) async -> Bool {
        guard let first = frames.first, frames.allSatisfy({ $0.target == first.target }), selectsAll(frames),
              let permit = await requestlessReplyPermit(first) else { return false }
        // Selection or state may have moved during the await; the gate itself rejects a revoked permit.
        guard selectsAll(frames), permit.performIfCurrent({ !Task.isCancelled && enqueue() }) == true else {
            return false
        }
        for frame in frames { noteReplyDelivered(frame) }
        return true
    }

    private func selectsAll(_ frames: [Frame]) -> Bool {
        frames.allSatisfy { selectsRequestlessReplyTarget($0, lastInput: nil) }
    }

    /// Delivers to this connection only while it still selects the target (and still holds `lastInput`, when
    /// given) and the host permit is current. Returns the selection it delivered under, so later frames of the same
    /// reply can be pinned to it (#370); nil when nothing was enqueued.
    func enqueueRoutedReply(
        _ frame: Frame, lastInput: LastInputRoute? = nil, enqueue: @Sendable () -> Bool
    ) async -> LastInputLedger.Entry? {
        guard selectsRequestlessReplyTarget(frame, lastInput: lastInput),
              let permit = await requestlessReplyPermit(frame) else { return nil }
        // Selection or state may have moved during the awaits; the gate itself rejects a revoked permit.
        guard selectsRequestlessReplyTarget(frame, lastInput: lastInput) else { return nil }
        guard permit.performIfCurrent({ !Task.isCancelled && enqueue() }) == true else { return nil }
        noteReplyDelivered(frame)
        return .init(connection: connectionID, generation: selectionGeneration, at: requestClock())
    }

    /// One actor step captures every association before retirement, a send, or a privacy drop can erase it.
    func queuedAudioStopTargets(_ queue: ReplyAudioQueue? = nil, stop: ReplyAudioQueue.Stop? = nil) -> Set<String>? {
        guard case .ready = state else { return nil }
        var targets = lastInputLedger?.targets(on: connectionID, inFlight: repliesInFlight) ?? []
        if let selectedTarget { targets.insert(selectedTarget) }
        #if os(macOS)
        if let routes = authorizer.voiceRoutes {
            targets.formUnion(routes.routes.map(\.target).filter { covers($0) })
        }
        #endif
        targets.formUnion(replyRequests.values.map { $0.context.binding.targetID })
        if let queue, let stop { return queue.captureTargets(targets, through: stop) }
        return targets
    }

    /// The hold delays resolution only. It never permits a later selection to change the captured associations.
    nonisolated func markQueuedAudioStopped(
        _ queue: ReplyAudioQueue, stop: ReplyAudioQueue.Stop, targets: Set<String>?
    ) async {
        await stop.beforeSnapshot?()
        queue.resolve(stop, targets: targets)
    }

    /// Tracks which replies' audio is mid-stream on this connection, so a stop knows what to cut (#309).
    private func noteReplyDelivered(_ frame: Frame) {
        guard case .audio(let audio) = frame.payload, let reply = audio.reply else { return }
        repliesInFlight.removeAll { $0 == reply.id }
        defer { lastInputLedger?.trackFlights(repliesInFlight, frame: frame, connection: connectionID) }
        if audio.isFinal { return }
        // An abandoned stream never sends its final frame, so the oldest entry gives way: a live reply is always
        // tracked, and a stale one can at worst be stopped again.
        repliesInFlight.append(reply.id)
        repliesInFlight.removeFirst(max(0, repliesInFlight.count - Self.playbackStopLimit))
    }

    static let playbackStopLimit = 64

    /// A reply refused while private (#735 S-2c) is stopped like a dismissed one: its later frames are refused too.
    func stopHeldReply(_ id: UUID) {
        replyRequests = replyRequests.filter { $0.value.descriptor?.id != id }
        guard !stoppedReplies.contains(id) else { return }
        recordStoppedReply(id)
        stoppedReplies.append(id)
        stoppedReplies.removeFirst(max(0, stoppedReplies.count - Self.playbackStopLimit))
        repliesInFlight.removeAll { $0 == id }
    }

    /// Drops every reply record (#735 S-2c): a pending handoff then commits as unowned, and a reply that arrives
    /// for any of them later finds no recipient. Returns how many were dropped.
    func dropRepliesForPrivacy() -> Int {
        let dropped = replyRequests.count
        replyRequests.removeAll()
        evictedForHandoff.removeAll()
        return dropped
    }

    func hasStopped(_ frame: Frame) -> Bool {
        Self.replyID(frame).map(stoppedReplies.contains) ?? false
    }

    nonisolated static func replyID(_ frame: Frame) -> UUID? {
        switch frame.payload {
        case .text(let text): text.reply?.id
        case .audio(let audio): audio.reply?.id
        default: nil
        }
    }

    /// The owner's spoken mute or unmute (#404) as a `set_reply_mute` frame, for a ready device that advertised
    /// `reply_mute`; nil for any other, since an older device refuses an unknown command as malformed.
    func replyMuteFrame(muted: Bool) -> Frame? {
        guard case .ready(let version) = state, peerCapabilities.contains(ReplyMute.capability) else { return nil }
        return response(.setReplyMute(muted: muted), version: version)
    }

    /// A `dismiss` asked to stop playback (#309). Every reply mid-stream on this connection is stopped: its
    /// remaining frames are refused, so the reply CLI retires its renderer. The `stop_playback` frame is
    /// returned only for a ready device that advertised it; an older device would refuse it as malformed.
    func stopReplyPlayback(
        queue: ReplyAudioQueue? = nil, stop: ReplyAudioQueue.Stop? = nil, requestCutoff: UInt64? = nil,
        preservingRequests: Bool = false
    ) -> VoicePlaybackStopResult {
        guard case .ready(let version) = state else { return VoicePlaybackStopResult(frame: nil, stopped: []) }
        let targets = queuedAudioStopTargets(queue, stop: stop)
        // Mute retires in-flight playback only. Its control barrier prevents any newer flight until the stop.
        var laterReplies: Set<UUID> = []
        if let stop, stop.requestCutoff == nil {
            // Playback only (#1644). Keep the normal stopped-reply ledger and queued audio marks,
            // but a recipient still waiting for its first audio has nothing playing to cancel.
            laterReplies = queue?.repliesIssued(after: stop) ?? []
        } else if !preservingRequests {
            // Acceptance precedes this actor hop. Preserve later requests, even without tickets/descriptors.
            let cutoff = stop?.requestCutoff ?? requestCutoff ?? ReplyConnectionStopGate.accept(connectionID)
            let laterRequests = replyRequests.values.filter { $0.admissionPosition > cutoff }
            laterReplies = Set(laterRequests.compactMap { $0.descriptor?.id })
                .union(stop.flatMap { queue?.repliesIssued(after: $0) } ?? [])
            replyRequests = replyRequests.filter { $0.value.audioFinished || $0.value.admissionPosition > cutoff }
            evictedForHandoff = evictedForHandoff.filter { $0.value.request.admissionPosition > cutoff }
        }
        let retired = repliesInFlight.filter { !laterReplies.contains($0) }
        var retained: Set<UUID> = []
        for (id, request) in replyRequests where request.descriptor.map({ retired.contains($0.id) }) == true {
            replyRequests[id]?.audioStopped = true
            if let reply = request.descriptor { retained.insert(reply.id) }
        }
        // Capable mute retires retained requests' audio only: whole-reply ledgers would also refuse
        // their pending text/cards. Requestless flights have no persistent media flag; keep their
        // existing whole-reply stops. Cancelling stops retain exactly the same ledger membership.
        let stopped = preservingRequests ? retired.filter { !retained.contains($0) } : retired
        stoppedReplies.append(contentsOf: stopped)
        stoppedReplies.removeFirst(max(0, stoppedReplies.count - Self.playbackStopLimit))
        repliesInFlight.removeAll { !laterReplies.contains($0) }
        guard peerCapabilities.contains(PlaybackStop.capability) else {
            return VoicePlaybackStopResult(frame: nil, stopped: stopped, targets: targets)
        }
        return VoicePlaybackStopResult(frame: response(.stopPlayback, version: version),
                                       stopped: stopped, targets: targets)
    }
}

extension WebSocketPeer {
    func replyPublicationStatus(_ frame: Frame) async -> ReplyPublicationStatus {
        // Terminal retirement precedes actor callbacks. Preparation is side-effect-free, and final
        // enqueue independently rechecks transport authority rather than trusting this status snapshot.
        guard await prepareReplyPublication(frame, waitForControl: false) != nil else { return .absent }
        let status = await session.replyPublicationStatus(frame)
        guard await prepareReplyPublication(frame, waitForControl: false) != nil else { return .absent }
        return status
    }

    /// Attempts only this negotiated connection's successfully dispatched, still-current request. While
    /// `hold` holds this connection (#735 S-2c) the enqueue refuses, which also drops the request's record.
    func deliverHostReply(
        _ frame: Frame, hold: PrivateReplyHold? = nil, onLateSuccess: (@Sendable () -> Void)? = nil
    ) async -> ReplyFrameDelivery<Void> {
        let connection = session.connectionID
        let held = Mutex(false)
        if ReplyAudioScope.admission != nil { await ReplyAudioEnqueueTesting.beforeEnqueue?() }
        while !Task.isCancelled {
            await ReplyConnectionStopGate.waitForControl(connection)
            let retry = ReplyPublicationRetry()
            guard !ended, await session.unleasedBindingIsCurrent(frame),
                  let prepared = await prepareReplyPublication(frame, onLateSuccess: onLateSuccess) else {
                return .refused
            }
            let accepted = await ReplyStopScope.$retry.withValue(retry) {
                await session.enqueueHostReply(frame, enqueue: { commit in
                    Self.enqueue([prepared], unless: hold, connection, held: held, commit: commit)
                })
            }
            if accepted { return replyDelivery(await prepared.result(), receipt: ()) }
            if !retry.isBlocked { return held.withLock { $0 } ? .held : .refused }
            // A stop won after the wait. No bytes or request-state changes occurred; await its control and retry.
        }
        return .refused
    }

    func admitsRequestlessReply(_ frame: Frame, lastInput: LastInputRoute? = nil) async -> Bool {
        guard await session.admitsRequestlessReply(frame, lastInput: lastInput) else { return false }
        // A retiring transport cannot be the single recipient.
        return await prepareReplyPublication(frame, waitForControl: false) != nil
    }

    /// Host-originated to this one connection (rightyo#105 acknowledgements): no route, no pin.
    func deliverRequestlessReply(
        _ frame: Frame, onLateSuccess: (@Sendable () -> Void)? = nil
    ) async -> ReplyFrameDelivery<LastInputLedger.Entry> {
        await deliverRoutedReply(frame, onLateSuccess: onLateSuccess)
    }

    /// A host clip that respects privacy (#913), to this one connection: its frames are decided under one check of
    /// `hold`, so every frame is enqueued or none is, never its words without its audio; then each is awaited in order.
    /// One delivery per frame, or one `.held` or `.refused` when none was enqueued. Only the hand-offs run under the
    /// hold's lock, never a wait for their completion.
    func deliverRequestlessClip(
        _ frames: [Frame], hold: PrivateReplyHold, onLateSuccess: [@Sendable () -> Void]
    ) async -> [ReplyFrameDelivery<Void>] {
        let connection = session.connectionID
        let held = Mutex(false)
        while !Task.isCancelled {
            await ReplyConnectionStopGate.waitForControl(connection)
            let retry = ReplyPublicationRetry()
            var tickets: [PreparedWebSocketReply] = []
            for (frame, callback) in zip(frames, onLateSuccess) {
                if let ticket = await prepareReplyPublication(frame, onLateSuccess: callback) { tickets.append(ticket) }
            }
            let prepared = tickets
            let accepted = await ReplyStopScope.$retry.withValue(retry) {
                guard !ended, !frames.isEmpty, prepared.count == frames.count else { return false }
                return await session.enqueueRequestlessClip(frames, enqueue: {
                    Self.enqueue(prepared, unless: hold, connection, held: held)
                })
            }
            if accepted {
                var deliveries: [ReplyFrameDelivery<Void>] = []
                for ticket in prepared { deliveries.append(replyDelivery(await ticket.result(), receipt: ())) }
                return deliveries
            }
            if !retry.isBlocked { return [held.withLock { $0 } ? .held : .refused] }
        }
        return [.refused]
    }

    /// Returns the selection the reply was delivered under, so its later frames can be pinned to it (#370). The
    /// agent's replies pass `hold` (#735 S-2c), checked in the enqueue; of the host's own clips, only those that
    /// respect privacy pass it (#913).
    func deliverRoutedReply(
        _ frame: Frame, lastInput: LastInputRoute? = nil, hold: PrivateReplyHold? = nil,
        onLateSuccess: (@Sendable () -> Void)? = nil
    ) async -> ReplyFrameDelivery<LastInputLedger.Entry> {
        let connection = session.connectionID
        let held = Mutex(false)
        if ReplyAudioScope.admission != nil { await ReplyAudioEnqueueTesting.beforeEnqueue?() }
        while !Task.isCancelled {
            await ReplyConnectionStopGate.waitForControl(connection)
            let retry = ReplyPublicationRetry()
            guard !ended, let prepared = await prepareReplyPublication(frame, onLateSuccess: onLateSuccess) else {
                return .refused
            }
            let delivered = await ReplyStopScope.$retry.withValue(retry) {
                await session.enqueueRoutedReply(frame, lastInput: lastInput, enqueue: {
                    Self.enqueue([prepared], unless: hold, connection, held: held)
                })
            }
            if let delivered { return replyDelivery(await prepared.result(), receipt: delivered) }
            if !retry.isBlocked { return held.withLock { $0 } ? .held : .refused }
        }
        return .refused
    }

    /// The final enqueue of `prepared`, in order, stopping at the first refused: under one check of `hold`'s lock
    /// when one is given (#913), so no frame is enqueued once privacy has set it; a hold refusal is recorded in `held`.
    private static func enqueue(
        _ prepared: [PreparedWebSocketReply], unless hold: PrivateReplyHold?, _ connection: UUID,
        held: borrowing Mutex<Bool>, commit: ReplyTransportCommit = { $0() }
    ) -> Bool {
        func send(_ commit: ReplyTransportCommit) -> Bool {
            let enqueue = { !ReplyAudioEnqueueTesting.rejectTransport && prepared.allSatisfy { $0.enqueue() } }
            if let admission = ReplyAudioScope.admission {
                return admission.enqueue(connection: connection, publishing: true) {
                    commit { ReplyConnectionStopGate.commit(connection, enqueue) }
                }
            }
            return commit { ReplyConnectionStopGate.commit(connection, enqueue) }
        }
        guard let hold else { return send(commit) }
        var attempted = false
        let enqueued = hold.unlessHeld(connection) {
            attempted = true
            return send(commit)
        }
        if !attempted { held.withLock { $0 = true } }
        return enqueued
    }

    private func replyDelivery<Receipt: Sendable>(
        _ outcome: PreparedWebSocketReply.Outcome, receipt: Receipt
    ) -> ReplyFrameDelivery<Receipt> {
        if replySendSucceeded(outcome) { return .delivered(receipt) }
        if case .abandoned = outcome { return .abandoned }
        return .refused
    }
}

extension WebSocketListener {
    public func replyAudio(_ request: LocalReplyAudioRequest) async throws -> LocalReplyAudioReport {
        do { return try await handleReplyAudio(request) } catch {
            logAudioRefusal(request, error: error)
            throw error
        }
    }
    private func handleReplyAudio(_ request: LocalReplyAudioRequest) async throws -> LocalReplyAudioReport {
        guard !stopped, readyResult != nil else { throw LocalReplyRefusal.listenerNotReady }
        guard request.kind == "reply-audio" else { throw LocalReplyRefusal.decodeFailure }
        if request.action == "enqueue" { return try enqueueAudioJob(request) }
        if request.action == "release" { return try releaseAudioJob(request) }
        let admission: ReplyAudioAdmission, frame: Frame
        do { (admission, frame) = try queuedAudioFrame(request) } catch {
            if let ticket = request.ticket { replyAudioQueue.release(ticket) }
            throw error
        }
        let ticket = admission.ticket
        do {
            try await publishQueuedAudio(admission, frame: frame)
        } catch ReplyAudioProbe.admitted {
            replyAudioQueue.admitted(ticket)
            return LocalReplyAudioReport()
        } catch {
            guard let reason = admission.skipped.withLock({ $0 }) else {
                retireAudioAfterFailure(ticket, error: error)
                throw error
            }
            return skippedAudio(admission, frame: frame, reason: reason)
        }
        if request.action == "publish", case .audio(let audio) = frame.payload, audio.isFinal {
            replyAudioQueue.finish(ticket)
        }
        return LocalReplyAudioReport()
    }

    private func releaseAudioJob(_ request: LocalReplyAudioRequest) throws -> LocalReplyAudioReport {
        guard let ticket = request.ticket, request.frame == nil, replyAudioQueue.issued(ticket) else {
            throw LocalReplyRefusal.invalidReplyPayload
        }
        replyAudioQueue.release(ticket)
        return LocalReplyAudioReport()
    }
    private func retireAudioAfterFailure(_ ticket: LocalReplyAudioTicket, error: any Error) {
        let refusal = LocalReplyRefusal(error)
        guard refusal != .requestPending else {
            replyAudioQueue.admitted(ticket)
            return
        }
        guard refusal == .publicationFailed && replyAudioQueue.allowRecovery(ticket) else {
            replyAudioQueue.release(ticket)
            return
        }
    }
    private func logAudioRefusal(_ request: LocalReplyAudioRequest, error: any Error) {
        let refusal = LocalReplyRefusal(error)
        let reason = if error is CancellationError { "cancelled" } else {
            refusal == .publicationFailed ? "publication_failed" : refusal.rawValue
        }
        let id = request.frame.flatMap { frame -> UUID? in
            if case .audio(let audio) = frame.payload { return audio.reply?.requestID }
            return nil
        }
        let ticket = request.ticket.map { String($0.position) } ?? "none"
        log(WebSocketListenerEvent(event: "reply_audio_refused",
            detail: "reason=\(reason) request=\(id?.uuidString ?? "none") ticket=\(ticket)"))
    }
    private func skippedAudio(
        _ admission: ReplyAudioAdmission, frame: Frame, reason: String
    ) -> LocalReplyAudioReport {
        let ticket = admission.ticket
        let requestID = if case .audio(let audio) = frame.payload { audio.reply?.requestID } else { nil as UUID? }
        if replyAudioQueue.firstSkip(ticket) {
            log(WebSocketListenerEvent(event: "reply_audio_skipped",
                detail: "reason=\(reason) request=\(requestID?.uuidString ?? "none") ticket=\(ticket.position)"))
        }
        if reason != "terminal_only" { replyAudioQueue.finish(ticket) }
        return LocalReplyAudioReport(skipped: true, reason: reason)
    }

    private func publishQueuedAudio(_ admission: ReplyAudioAdmission, frame: Frame) async throws {
        _ = try validatedReply(frame)
        while true {
            if !admission.checksRequest { try await replyAudioQueue.waitForStops(admission.ticket) }
            admission.pending.withLock { $0 = false }
            do {
                guard admission.enqueue(connection: nil, { true }) else { throw ReplyAudioProbe.stopped }
                _ = try await ReplyAudioScope.$admission.withValue(admission) { try await publish(frame) }
                return
            } catch {
                // Acceptance can race any routing await. Retry only if the final lock refused a pending stop.
                guard admission.pending.withLock({ $0 }) else { throw error }
            }
        }
    }

    private func queuedAudioFrame(_ request: LocalReplyAudioRequest) throws -> (ReplyAudioAdmission, Frame) {
        guard ["check", "publish"].contains(request.action), let ticket = request.ticket,
              replyAudioQueue.issued(ticket),
              let frame = request.frame,
              case .audio(let audio) = frame.payload, let target = frame.target else {
            throw LocalReplyRefusal.invalidReplyPayload
        }
        replyAudioQueue.associate(ticket, frame: frame)
        return (ReplyAudioAdmission(queue: replyAudioQueue, ticket: ticket,
                                    probe: request.action == "check", correlated: audio.reply?.requestID != nil,
                                    target: target,
                                    terminal: replyAudioQueue.recoveryTerminal(ticket, frame: frame)), frame)
    }

    private func enqueueAudioJob(_ request: LocalReplyAudioRequest) throws -> LocalReplyAudioReport {
        guard request.ticket == nil else { throw LocalReplyRefusal.invalidReplyPayload }
        if let frame = request.frame {
            _ = try validatedReply(frame)
            guard case .audio = frame.payload, frame.target != nil else { throw LocalReplyRefusal.invalidReplyPayload }
        }
        do { return LocalReplyAudioReport(ticket: try replyAudioQueue.ticket(frame: request.frame)) } catch
            ReplyAudioQueue.Refusal.capacity {
            let requestID = request.frame.flatMap { frame -> UUID? in
                if case .audio(let audio) = frame.payload { return audio.reply?.requestID }
                return nil
            }
            log(WebSocketListenerEvent(event: "reply_audio_refused",
                detail: "reason=capacity request=\(requestID?.uuidString ?? "none")"))
            // Ordinary, non-retriable refusal. Ticket issuance never publishes or retires the text/card.
            return LocalReplyAudioReport(skipped: true, reason: "capacity")
        }
    }

    /// Uses the ordinary resolved route, including request ownership and an existing text pin. A probe changes
    /// no flight/request/pin state; publication repeats this check inside the final transport enqueue as well.
    private func queuedAudioDecision(on peer: WebSocketPeer) throws {
        guard let admission = ReplyAudioScope.admission else { return }
        guard admission.enqueue(connection: peer.session.connectionID, { true }) else {
            throw ReplyAudioProbe.stopped
        }
        if admission.probe { throw ReplyAudioProbe.admitted }
    }

    /// Forwards a provider turn's end (#430) to the session that owns its reply record, found by connection id.
    public func providerTurnEnded(_ context: ProviderTurnContext) async {
        for peer in peers.values where peer.session.connectionID == context.connectionID {
            await peer.session.providerTurnEnded(context)
        }
    }

    /// Publishes a correlated reply only to its requesting connection. An ambiguous legacy reply reaches nobody,
    /// except the device the user is listening on when it is among the selectors (#230).
    /// Encoding and decoding at this trust boundary applies the same size, identity, stream, and provenance
    /// validation as a network sender; programmatically constructed mismatches cannot bypass it.
    @discardableResult
    public func publish(_ frame: Frame) async throws -> Int {
        guard !stopped, readyResult != nil else { throw WebSocketListenerError.stoppedBeforeReady }
        let validated = try validatedReply(frame)
        if await isStopped(validated) { throw LocalReplyRefusal.replyStopped }
        // Fresh host-minted UUIDs establish origin ownership. This scan is an admission snapshot,
        // not a transactional global directory or a UUID-collision proof. Never enqueue during it.
        var candidate: (WebSocketPeer, ReplyPublicationStatus)?
        for peer in Array(peers.values) {
            try await refuseStoppedPrivateReply(validated, on: peer)
            let status = await peer.replyPublicationStatus(validated)
            guard status != .absent else { continue }
            guard candidate == nil else { throw LocalReplyRefusal.notUniqueRecipient }
            candidate = (peer, status)
        }
        try Task.checkCancellation()
        guard !stopped else { throw WebSocketListenerError.stoppedBeforeReady }
        guard let (peer, status) = candidate else {
            return try await publishUncorrelated(validated)
        }
        // This refusal has made zero enqueue attempts. Only this code permits bounded same-frame retry.
        guard status == .ready else { throw LocalReplyRefusal.requestPending }
        try queuedAudioDecision(on: peer)
        await peer.session.bindQueuedReplyAuthority(validated, queue: replyAudioQueue)
        let late = await peer.session.answersLate(validated)
        // The snapshot may already be stale. Final synchronous gates decide; later send completion
        // failure is ambiguous and must never be treated as a safe pre-publication retry.
        _ = try await requireDelivery(await peer.deliverHostReply(
            validated, hold: replyHold, onLateSuccess: lateEchoObservation(validated)
        ), frame: validated, on: peer)
        if let peerID = peers.first(where: { $0.value === peer })?.key {
            noteRoute(validated, to: peerID, path: late ? "request_late" : "request")
        }
        return 1
    }

    private func refuseStoppedPrivateReply(_ frame: Frame, on peer: WebSocketPeer) async throws {
        if replyHold.holds(peer.session.connectionID), await peer.session.hasStoppedReplyCandidate(frame) {
            throw await refusal(frame, on: peer, held: true)
        }
    }

    /// #370 audit: which path delivered a reply, once per reply (its first delivered frame). The event
    /// names only the listener connection id `session_connected` already logs and a fixed path token.
    private func noteRoute(_ frame: Frame, to peer: UUID, path: String) {
        if case .text = frame.payload, let reply = HostSession.replyID(frame), let connection = peers[peer] {
            replyAudioQueue.deliveredText(reply, to: connection.session.connectionID)
        }
        guard let reply = HostSession.replyID(frame), lastInput.firstRoute(of: reply) else { return }
        log(WebSocketListenerEvent(event: "reply_routed", sessionID: peer, detail: "path=\(path)"))
    }

    /// Demo-era single-terminal bridge (#188): with the opt-in flag, a reply carrying no request reference
    /// reaches the one live connection selecting its target. Any explicit reference that is not currently
    /// owned keeps today's refusal, as do zero selecting connections, and several unless one of them owns the active
    /// ambient stream (#230); this is bounded, not a return to broadcast. The scan is a snapshot;
    /// uniqueness is not rescanned at enqueue.
    private func publishUncorrelated(_ frame: Frame) async throws -> Int {
        guard singleTerminalReplyFallback else { throw LocalReplyRefusal.noRecipient }
        if let delivered = try await publishToLastInput(frame) { return delivered }
        var candidates: [(UUID, WebSocketPeer)] = []
        for (id, peer) in Array(peers) where await peer.admitsRequestlessReply(frame) {
            candidates.append((id, peer))
        }
        try Task.checkCancellation()
        guard !stopped else { throw WebSocketListenerError.stoppedBeforeReady }
        // The whole scan completes first so the refusal code never depends on peer iteration order. Several selecting
        // devices and no current last input (#230): the one the user is listening on, if it is among them, else refuse.
        var path = "single_selector"
        if candidates.count > 1 {
            guard let owner = ambient?.activeConnection(),
                  let listening = candidates.first(where: { $0.1.session.connectionID == owner }) else {
                throw LocalReplyRefusal.notUniqueRecipient
            }
            (candidates, path) = ([listening], "ambient_owner")
        }
        // A stop that landed during the scan made its own connection refuse, which could leave another connection
        // as the only candidate; check again before handing the reply to it.
        if await isStopped(frame) { throw LocalReplyRefusal.replyStopped }
        guard let (peerID, candidate) = candidates.first else { throw LocalReplyRefusal.noRecipient }
        try queuedAudioDecision(on: candidate)
        let delivered = try await requireDelivery(await candidate.deliverRoutedReply(
            frame, hold: replyHold, onLateSuccess: lateEchoObservation(frame)
        ), frame: frame, on: candidate)
        // An abandoned frame gets no pin: pins outlive last-input expiry and would extend routing authority.
        pin(frame, to: delivered)
        noteRoute(frame, to: peerID, path: path)
        return 1
    }

    /// #370: a request-less reply goes to its target's last input device, even when several devices select the
    /// target, through the same selection, permit, transport and stop gates as the single-selector path. Nil when
    /// there is no current last input device for the target (none recorded, disconnected, selected away or
    /// reselected, or expired): the single-selector rule then applies unchanged. A reply that already started on one
    /// device continues only there, and is refused rather than moved when that device is gone.
    private func publishToLastInput(_ frame: Frame) async throws -> Int? {
        guard let route = lastInputRoute(frame) else { return nil }
        guard let (peerID, peer) = peers.first(where: { $0.value.session.connectionID == route.entry.connection }),
              await peer.admitsRequestlessReply(frame, lastInput: route) else {
            if route.pinned { throw LocalReplyRefusal.noRecipient }
            return nil
        }
        try Task.checkCancellation()
        guard !stopped else { throw WebSocketListenerError.stoppedBeforeReady }
        if await isStopped(frame) { throw LocalReplyRefusal.replyStopped }
        try queuedAudioDecision(on: peer)
        let delivered = try await requireDelivery(
            await peer.deliverRoutedReply(
                frame, lastInput: route, hold: replyHold, onLateSuccess: lateEchoObservation(frame)
            ), frame: frame, on: peer
        )
        pin(frame, to: delivered)
        noteRoute(frame, to: peerID, path: "last_input")
        return 1
    }

    /// The reply's pin when it has one, else its target's last input record. Side-effect-free.
    func lastInputRoute(_ frame: Frame) -> LastInputRoute? {
        guard let target = frame.target, let reply = HostSession.replyID(frame) else { return nil }
        if let pinned = lastInput.pinned(reply, target: target) { return LastInputRoute(entry: pinned, pinned: true) }
        return lastInput.latest(for: target).map { LastInputRoute(entry: $0, pinned: false) }
    }

    private func pin(_ frame: Frame, to entry: LastInputLedger.Entry) {
        guard let target = frame.target, let reply = HostSession.replyID(frame) else { return }
        lastInput.pin(reply, target: target, to: entry)
    }

    /// Internal, not private, so a test can hand it a `.held` result directly (#913).
    func requireDelivery<Receipt: Sendable>(
        _ delivery: ReplyFrameDelivery<Receipt>, frame: Frame, on peer: WebSocketPeer
    ) async throws -> Receipt {
        guard case .delivered(let receipt) = delivery else {
            throw await refusal(frame, on: peer, held: delivery.isHeld)
        }
        ambient?.observeReply(frame)
        return receipt
    }

    /// Sendable wiring only records in memory under locks; late callbacks cannot restart an ended stream.
    func lateEchoObservation(_ frame: Frame) -> @Sendable () -> Void {
        { [weak ambient] in ambient?.observeReply(frame) }
    }

    /// Why an unconfirmed delivery, including an abandoned enqueue, was refused: `privacyHeld` when the hold refused
    /// it (`held`, decided with the enqueue, #913) or while its connection is private (#735 S-2c), which also stops
    /// later frames; `publicationFailed` otherwise. `held` is never re-read, so an exit released in between cannot
    /// turn a held reply into `publicationFailed` and leave it unstopped.
    private func refusal(_ frame: Frame, on peer: WebSocketPeer, held: Bool) async -> LocalReplyRefusal {
        guard held || replyHold.holds(peer.session.connectionID) else { return .publicationFailed }
        if let id = HostSession.replyID(frame) {
            await peer.session.stopHeldReply(id)
            stoppedReplyIDs.record(id)
        }
        return .privacyHeld
    }

    /// Privacy taken on `connection` (#735 S-2c): every reply record its session holds is dropped, committed or
    /// pending, so no answer to a request made before the entry plays later, during privacy or after it. Returns how
    /// many were dropped (a count only).
    func dropPrivateReplies(connection: UUID, stop: ReplyAudioQueue.Stop?) async -> Int {
        defer { if let stop { replyAudioQueue.resolve(stop, targets: nil) } }
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }) else {
            return 0
        }
        // Runs for every privacy entry, even when its later announcement has no clip. The serial
        // notice queue completes this mark before releasing the hold on a fast entry then exit.
        if let stop {
            let targets = await peer.session.queuedAudioStopTargets(replyAudioQueue, stop: stop)
            await peer.session.markQueuedAudioStopped(replyAudioQueue, stop: stop, targets: targets)
        }
        return await peer.session.dropRepliesForPrivacy()
    }

    /// A reply stopped on any connection is refused everywhere (#309), so a stop never hands the rest of it to
    /// another connection selecting its target. The listener's record outlives the connection; the per-session scan
    /// covers a stop still between its session and the listener, including one whose peer has since ended.
    private func isStopped(_ frame: Frame) async -> Bool {
        if let id = HostSession.replyID(frame), stoppedReplyIDs.contains(id) { return true }
        for session in peers.values.map(\.session) + stopsInFlight.values where await session.hasStopped(frame) {
            return true
        }
        return false
    }

    private func validatedReply(_ frame: Frame) throws -> Frame {
        guard let encoded = try? FrameCoding.encode(frame),
              let validated = try? FrameCoding.decode(encoded),
              validated == frame else {
            throw WebSocketListenerError.invalidReply
        }
        guard validated.source.compare(
            hostName, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")
        ) == .orderedSame else { throw WebSocketListenerError.sourceHostMismatch }
        switch validated.payload {
        case .text(let text) where text.isFinal && text.reply != nil: break
        case .audio(let audio) where audio.reply != nil: break
        default: throw WebSocketListenerError.invalidReply
        }
        return validated
    }
}

// Segment authority is connection-local; counts and fixed outcomes are the only diagnostics.
extension HostSession {
    func replyFrameForPeer(_ frame: Frame) -> Frame {
        guard case .audio(var audio) = frame.payload, audio.reply != nil,
              !peerCapabilities.contains(ReplySegments.capability) else { return frame }
        audio.isSegmentEnd = false
        var legacy = frame
        legacy.payload = .audio(audio)
        return legacy
    }

    func receiveReplyYield(_ frame: Frame, reply: UUID, segment: Int) async -> HostSessionResult {
        guard case .ready = state, peerCapabilities.contains(ReplySegments.capability),
              await authorizer.authorize(frame) == .allow else {
            return refuseReplyYield(segment: segment)
        }
        // An injected authorizer may suspend while the connection closes.
        guard case .ready = state else {
            return refuseReplyYield(segment: segment)
        }
        let accepted = repliesInFlight.contains(reply)
        if accepted { stopHeldReply(reply) }
        logReplyEvent("reply_yield", detail: "outcome=\(accepted ? "accepted" : "ignored") segment=\(segment)")
        return HostSessionResult(frames: [])
    }

    func refuseReplyYield(segment: Int) -> HostSessionResult {
        logReplyEvent("reply_yield", detail: "outcome=not_authorized segment=\(segment)")
        return failure(.unauthorized, "terminal action is not authorized", close: false)
    }

    func logReplyEvent(_ event: String, detail: String) {
        replyEvent(WebSocketListenerEvent(event: event, sessionID: connectionID, detail: detail))
    }
}

/// Shared stop memory outlives a peer, with no actor-hop gap between session stop and listener refusal.
final class ReplyStopLedger: Sendable {
    private let ids = Mutex<[UUID]>([])
    func contains(_ id: UUID) -> Bool { ids.withLock { $0.contains(id) } }
    func record(_ id: UUID) {
        ids.withLock { ids in
            guard !ids.contains(id) else { return }
            ids.append(id)
            ids.removeFirst(max(0, ids.count - HostSession.playbackStopLimit))
        }
    }
}
