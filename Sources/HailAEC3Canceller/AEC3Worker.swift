import Dispatch
import HailCore
import Synchronization
// swiftlint:disable file_length

/// The executor schedules one drain at a time. Tests can run it inline or hold it past a deadline.
final class AEC3Worker: Sendable {
    typealias Executor = @Sendable (@escaping @Sendable () -> Void) -> Void

    struct Block: Sendable {
        let format: EchoPCMFormat
        let source: Range<Int64>
        let readyFrom: Int64
        let reference: [Int16]
        let capture: [Int16]
    }

    private struct Mailbox {
        var generation: UInt64 = 0
        var pending: [Block] = []
        var draining = false
        var cleaned = AEC3PCMBuffer()
        var live: LiveResults?
        var diagnostics = EchoDiagnostics(state: .unconfigured)
    }

    enum Delivery {
        case synchronousLookup, separateLookup
    }

    private struct LiveResults {
        var frames: [EchoPCMFrame] = []
        var retiredThrough = Int64.min

        mutating func read(_ interval: Range<Int64>, retiring: Bool) -> [EchoPCMFrame] {
            let start = max(interval.lowerBound, retiredThrough)
            let ready = frames.compactMap { frame -> EchoPCMFrame? in
                guard let end = frame.endSample else { return nil }
                let lower = max(start, frame.startSample)
                let upper = min(interval.upperBound, end)
                guard lower < upper else { return nil }
                let channels = frame.format.channels
                let first = Int(lower - frame.startSample) * channels
                let count = Int(upper - lower) * channels
                return EchoPCMFrame(format: frame.format, startSample: lower,
                                    samples: Array(frame.samples[first..<(first + count)]))
            }
            if retiring {
                let deadline = max(retiredThrough, interval.upperBound)
                retiredThrough = deadline
                frames.removeAll { ($0.endSample ?? Int64.min) <= deadline }
            }
            return ready
        }
    }

    private struct Run {
        let generation: UInt64
        let native: AEC3Native
        var erle = AEC3ERLE()

        mutating func process(_ block: Block) throws(EchoCancellerError) -> (EchoDiagnostics, [Int16]) {
            var output = block.capture
            let power = AEC3ERLE.power(output)
            let delay = try native.process(reference: block.reference, capture: &output)
            let estimate = erle.update(reference: block.reference, capturePower: power, output: output)
            let ready = block.source.upperBound > block.readyFrom && delay != nil
            let health = EchoDiagnostics(state: ready ? .ready : .adapting, estimatedDelayMilliseconds: delay,
                                         coarseERLEDecibels: ready ? estimate : nil)
            return (health, output)
        }
    }

    static let maximumQueuedBlocks = 64
    private let executor: Executor
    private let calls: AEC3NativeCalls
    // Only configuration and the worker acquire this lock. The capture owner uses only the mailbox.
    private let run = Mutex<Run?>(nil)
    private let mailbox = Mutex(Mailbox())

    init(calls: AEC3NativeCalls, executor: Executor?) {
        self.calls = calls
        if let executor {
            self.executor = executor
        } else {
            let queue = DispatchQueue(label: "HailAEC3Canceller", qos: .userInitiated)
            self.executor = { work in queue.async(execute: work) }
        }
    }

    var diagnostics: EchoDiagnostics { mailbox.withLock { $0.diagnostics } }

    func prepare(format: EchoPCMFormat) throws(EchoCancellerError) {
        // Report creation failures during configuration. Discontinuities instead create on the worker.
        let health = invalidate(with: EchoDiagnostics(state: .adapting), delivery: .synchronousLookup)
        if case .failed(let error) = health.state { throw error }
        let generation = mailbox.withLock { $0.generation }
        try run.withLock { active throws(EchoCancellerError) in
            if case .failed(let error) = self.diagnostics.state { throw error }
            let native = try AEC3Native(format: format, calls: calls)
            active = Run(generation: generation, native: native)
        }
    }

    @discardableResult
    func invalidate(with diagnostics: EchoDiagnostics, delivery: Delivery? = nil) -> EchoDiagnostics {
        let health = mailbox.withLock { state in
            // A worker error can race a discontinuity or validation failure. Only reset clears it.
            if case .failed = state.diagnostics.state, diagnostics.state != .unconfigured {
                return state.diagnostics
            }
            state.generation &+= 1
            state.pending.removeAll()
            state.cleaned = AEC3PCMBuffer()
            let mode = delivery ?? (state.live == nil ? .synchronousLookup : .separateLookup)
            state.live = mode == .separateLookup ? LiveResults() : nil
            state.diagnostics = diagnostics
            return diagnostics
        }
        schedule()
        return health
    }

    func submit(_ block: Block) -> Bool {
        let accepted = mailbox.withLock { state in
            if case .failed = state.diagnostics.state { return false }
            guard state.pending.count < Self.maximumQueuedBlocks else { return false }
            state.pending.append(block)
            return true
        }
        if accepted { schedule() }
        return accepted
    }

    func take(_ interval: Range<Int64>, channels: Int) -> (samples: [Int16]?, diagnostics: EchoDiagnostics) {
        mailbox.withLock { state in
            let output = state.cleaned.take(interval, channels: channels)
            if let health = output.diagnostics { return (output.samples, health) }
            let latest = state.diagnostics
            if case .failed = latest.state { return (nil, latest) }
            let health = EchoDiagnostics(state: latest.requiresMasking ? .adapting : .outputUnavailable,
                                         estimatedDelayMilliseconds: latest.estimatedDelayMilliseconds)
            return (nil, health)
        }
    }

    func readReady(_ interval: Range<Int64>) -> [EchoPCMFrame] {
        mailbox.withLockIfAvailable { state in
            if case .failed = state.diagnostics.state { return [] }
            return state.live?.read(interval, retiring: false) ?? []
        } ?? []
    }

    func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame] {
        try mailbox.withLock { state throws(EchoCancellerError) in
            if case .failed(let error) = state.diagnostics.state { throw error }
            guard state.live != nil else { throw .unconfigured }
            return state.live?.read(interval, retiring: true) ?? []
        }
    }
}

extension AEC3Worker {
    private func schedule() {
        let start = mailbox.withLock { state in
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        if start { executor { [self] in drain() } }
    }

    private func drain() {
        while let next = takeJob() {
            let (generation, block) = next
            run.withLock { active in
                guard mailbox.withLock({ $0.generation == generation }) else { return }
                do {
                    if active?.generation != generation {
                        let native = try AEC3Native(format: block.format, calls: calls)
                        active = Run(generation: generation, native: native)
                    }
                    if let (health, output) = try active?.process(block) {
                        publish(output, health: health, for: block, generation: generation)
                    }
                } catch {
                    active = nil
                    mailbox.withLock { state in
                        // Even a retired call can fail. Only an explicit reset clears a latched failure.
                        if state.live != nil, state.generation != generation { return }
                        if case .failed = state.diagnostics.state { return }
                        state.pending.removeAll()
                        state.cleaned = AEC3PCMBuffer()
                        state.diagnostics = EchoDiagnostics(state: .failed(.processingFailed))
                    }
                }
            }
        }
    }

    private func takeJob() -> (UInt64, Block)? {
        // Retire a stale handle even if the new timeline has no complete block yet.
        run.withLock { active in
            let (generation, block) = mailbox.withLock { state in
                if state.pending.isEmpty {
                    state.draining = false
                    return (state.generation, nil as Block?)
                }
                return (state.generation, state.pending.removeFirst())
            }
            if active?.generation != generation { active = nil }
            return block.map { (generation, $0) }
        }
    }

    private func publish(_ output: [Int16], health: EchoDiagnostics, for block: Block, generation: UInt64) {
        let start = min(max(block.source.lowerBound, block.readyFrom), block.source.upperBound)
        let skipped = Int(start - block.source.lowerBound) * block.format.channels
        let validOutput = health.requiresMasking ? [] : Array(output.dropFirst(skipped))
        mailbox.withLock { state in
            guard state.generation == generation else { return }
            state.diagnostics = health
            if !validOutput.isEmpty {
                if state.live != nil {
                    Self.publishLive(validOutput, at: start, for: block, into: &state)
                    return
                }
                // take() also advances the deadline on masked callbacks. Expired spans never re-enter the stream.
                state.cleaned.append(validOutput, in: start..<block.source.upperBound,
                                     channels: block.format.channels, diagnostics: health)
            }
        }
    }

    private static func publishLive(_ samples: [Int16], at start: Int64, for block: Block, into state: inout Mailbox) {
        guard let live = state.live, block.source.upperBound > live.retiredThrough else { return }
        guard live.frames.count < maximumQueuedBlocks else {
            state.pending.removeAll()
            state.live = LiveResults()
            state.diagnostics = EchoDiagnostics(state: .failed(.processingFailed))
            return
        }
        state.live?.frames.append(EchoPCMFrame(format: block.format, startSample: start, samples: samples))
    }
}
