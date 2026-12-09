// swiftlint:disable file_length
import AudioToolbox
import AVFAudio
import Darwin
import Dispatch
import Foundation
import Synchronization

/// One capture run. The pacing queue owns both ring drains and the 10 ms delivery clock.
final class AmbientFrameEchoCapture: Sendable {
    static let format = EchoPCMFormat(sampleRate: 16_000, channels: 1)
    static let frameSamples = 160
    static let tickNanoseconds: UInt64 = 10_000_000
    static let stagingNanoseconds: UInt64 = 250_000_000

    struct Clock: Sendable {
        let ticks: @Sendable () -> UInt64
        let nanoseconds: @Sendable (UInt64) -> UInt64?

        static func host() -> Self {
            var info = mach_timebase_info_data_t()
            mach_timebase_info(&info)
            let numerator = UInt64(info.numer)
            let denominator = UInt64(info.denom)
            return Self(ticks: { mach_absolute_time() }, nanoseconds: { ticks in
                let product = ticks.multipliedFullWidth(by: numerator)
                guard product.high < denominator else { return nil }
                return denominator.dividingFullWidth(product).quotient
            })
        }

        var now: UInt64? { nanoseconds(ticks()) }
    }

    /// Proof of the same-engine reply path and of the offset for this particular qualified route.
    struct TimingProof: Sendable {
        let route: MacAmbientEchoRoute.Qualification
        let replyEngine: ObjectIdentifier
        let mixerToPlayoutNanoseconds: Int64
        let uncertaintyNanoseconds: UInt64
        var renderAnchor: AmbientEchoTapRing.Timing?
    }

    struct Options {
        let makeCanceller: @Sendable () -> any FrameEchoCanceller
        let timing: @MainActor (AVAudioEngine, MacAmbientEchoRoute.Qualification) -> TimingProof?
        let receive: @Sendable (Pending) -> Void
        var clock: Clock = .host()
        var automaticTicks = true
    }

    struct Binding: Sendable {
        let feed: AmbientEchoReferenceFeed
        let captureEngine: ObjectIdentifier
        let route: MacAmbientEchoRoute.Qualification?
        let qualifiedAt: UInt64
        let timing: TimingProof?
    }

    struct Delivery: Sendable {
        let startSample: Int64
        let outputLatencySamples: Int64
        /// Missed preceding 160-sample slots, represented as a single interval of timed silence.
        let missedSlots: UInt64
        let revocation: Revocation?
        var stagingNanoseconds: UInt64 { AmbientFrameEchoCapture.stagingNanoseconds }
        var allowsPCM: Bool { revocation?.isCurrent == true }
    }

    struct Pending: Sendable {
        fileprivate let candidate: EchoPCMFrame?
        let delivery: Delivery
        let diagnostics: EchoDiagnostics

        /// Recheck independently of the processing queue. The decision never calls back into the owner.
        func release() -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) {
            if delivery.allowsPCM, let candidate { return (candidate, diagnostics) }
            let frame = EchoPCMFrame(format: AmbientFrameEchoCapture.format, startSample: delivery.startSample,
                                     samples: Array(repeating: 0, count: AmbientFrameEchoCapture.frameSamples))
            return (frame, candidate == nil ? diagnostics : EchoDiagnostics(state: .outputUnavailable))
        }
    }

    struct Revocation: Sendable {
        fileprivate let validation: Validation
        fileprivate let epoch: UInt64
        fileprivate let stamp: AmbientEchoReferenceFeed.Stamp
        var isCurrent: Bool { validation.check(epoch: epoch, stamp: stamp) }
    }

    private let queue = DispatchQueue(label: "HailCore.AmbientFrameEchoCapture", qos: .userInitiated)
    fileprivate final class RunState: Sendable {
        let stopped = Atomic(false)
        var isRunning: Bool { !stopped.load(ordering: .sequentiallyConsistent) }
    }

    private let run = RunState()
    private let worker: CancellerContext
    // Accessed only on the pacing queue.
    private nonisolated(unsafe) var processor: Processor?
    private nonisolated(unsafe) var timer: (any DispatchSourceTimer)?

    init(clock: Clock, makeCanceller: @escaping @Sendable () -> any FrameEchoCanceller,
         automaticTicks: Bool = true, receive: @escaping @Sendable (Pending) -> Void) {
        worker = CancellerContext(makeCanceller: makeCanceller)
        queue.async { [self] in
            guard run.isRunning else { return }
            processor = Processor(clock: clock, worker: worker, queue: queue, run: run, receive: receive)
            if automaticTicks { startTimer() }
        }
    }

    func bind(_ binding: Binding) {
        guard run.isRunning, let drainer = binding.feed.bindDrainer() else { return }
        queue.async { [self] in
            guard run.isRunning else { return }
            processor?.bind(binding, drainer: drainer)
        }
    }

    /// The installation revokes its feed synchronously before graph teardown. Cleanup is queued.
    func stop() {
        run.stopped.store(true, ordering: .sequentiallyConsistent)
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            processor = nil
            worker.stop()
        }
    }

    /// Deterministic scheduler for synthetic runs. Graph lifecycle code never waits on this queue.
    func tickForTesting() {
        let finished = DispatchSemaphore(value: 0)
        queue.async { [self] in
            tick()
            finished.signal()
        }
        finished.wait()
    }

    /// Wait for already submitted canceller work and its completion during synthetic runs.
    func settleForTesting() {
        worker.queue.sync {}
        queue.sync {}
    }

    private func tick() {
        guard run.isRunning else { return }
        processor?.tick()
    }

    private func startTimer() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        source.activate()
    }
}

extension AmbientFrameEchoCapture {
    /// Published progress belongs to the owner; live counters and epochs also change independently at ingress.
    fileprivate final class Validation: Sendable {
        typealias Publications = (mic: AmbientEchoTapRing.Publication, render: AmbientEchoTapRing.Publication)
        private struct State {
            var epoch: UInt64 = 0
            var publications: Publications?
        }

        private let state = Mutex(State())
        private let run: RunState
        let binding: Binding

        init(_ binding: Binding, run: RunState) {
            self.binding = binding
            self.run = run
        }

        func invalidate() { state.withLock { $0.epoch &+= 1; $0.publications = nil } }

        func inspected(_ mic: AmbientEchoTapRing.Publication?, _ render: AmbientEchoTapRing.Publication?) {
            state.withLock { $0.publications = mic.flatMap { mic in render.map { (mic, $0) } } }
        }

        func ticket(_ stamp: AmbientEchoReferenceFeed.Stamp) -> Revocation {
            Revocation(validation: self, epoch: state.withLock { $0.epoch }, stamp: stamp)
        }

        func check(epoch: UInt64, stamp: AmbientEchoReferenceFeed.Stamp) -> Bool {
            state.withLock { state in
                let feed = binding.feed
                guard run.isRunning, epoch == state.epoch, let publications = state.publications,
                      stamp.route == 1, stamp.admission != nil, binding.route?.isValid == true,
                      !feed.isRetired, feed.publication(.microphone) == publications.mic,
                      feed.publication(.render) == publications.render else { return false }
                return stamp == feed.stamp && binding.route?.isValid == true && run.isRunning
            }
        }
    }

    private struct Submission: Sendable {
        let reference: EchoPCMFrame
        let capture: EchoPCMFrame
        let slot: Pace.Slot
        let ticket: Revocation
    }

    /// All calls, including construction, latency access, reset, and final release, stay on this queue.
    private final class CancellerContext: Sendable {
        typealias Result = (frame: EchoPCMFrame, diagnostics: EchoDiagnostics)

        let queue = DispatchQueue(label: "HailCore.AmbientFrameEchoCanceller", qos: .userInitiated)
        private let makeCanceller: @Sendable () -> any FrameEchoCanceller
        private nonisolated(unsafe) var canceller: (any FrameEchoCanceller)?
        private nonisolated(unsafe) var needsReset = false

        init(makeCanceller: @escaping @Sendable () -> any FrameEchoCanceller) {
            self.makeCanceller = makeCanceller
        }

        func configure(expectedLatency: Int64?, run: RunState, complete: @escaping @Sendable (Int64?) -> Void) {
            queue.async { [self] in
                guard run.isRunning else { return }
                let canceller = canceller ?? makeCanceller()
                self.canceller = canceller
                guard run.isRunning else { return }
                needsReset = true
                if (try? canceller.configure(format: AmbientFrameEchoCapture.format)) != nil {
                    let latency = canceller.outputLatencySamples
                    if latency >= 0, expectedLatency == nil || expectedLatency == latency {
                        complete(latency)
                        return
                    }
                }
                // AEC3 latches creation failures until explicitly reset.
                resetIfNeeded()
                complete(nil)
            }
        }

        func submit(_ job: Submission, clock: Clock, complete: @escaping @Sendable (Result?) -> Void) {
            queue.async { [self] in complete(process(job, clock: clock)) }
        }

        private func process(_ job: Submission, clock: Clock) -> Result? {
            guard let canceller else { return nil }
            do {
                guard job.slot.isOpen(on: clock), job.ticket.isCurrent else { return nil }
                try canceller.render(reference: job.reference)
                guard job.slot.isOpen(on: clock), job.ticket.isCurrent else { return nil }
                return try canceller.process(capture: job.capture)
            } catch {
                return nil
            }
        }

        func reset() {
            queue.async { [self] in resetIfNeeded() }
        }

        func stop() {
            queue.async { [self] in
                resetIfNeeded()
                canceller = nil
            }
        }

        private func resetIfNeeded() {
            if needsReset { canceller?.reset(); needsReset = false }
        }
    }

    // State is confined to the pacing queue. Worker callbacks only enqueue completions here.
    private final class Processor: @unchecked Sendable {
        private struct InFlight {
            let slot: Pace.Slot
            let due: Int64
            let generation: UInt64
        }

        private static let configureRetryNanoseconds: UInt64 = 100_000_000
        private let clock: Clock
        private let worker: CancellerContext
        private let queue: DispatchQueue
        private let run: RunState
        private let receive: @Sendable (Pending) -> Void
        private var input: Input?
        private var pace: Pace?
        private var deliveryOffset: Int64?
        private var latency: Int64?
        private var firstSubmission: Int64?
        private var configuredLatency: Int64?
        private var nextConfigure: UInt64 = 0
        private var generation: UInt64 = 0
        private var busy = false
        private var workerNeedsReset = false
        private var inFlight: InFlight?

        init(clock: Clock, worker: CancellerContext, queue: DispatchQueue, run: RunState,
             receive: @escaping @Sendable (Pending) -> Void) {
            self.clock = clock
            self.worker = worker
            self.queue = queue
            self.run = run
            self.receive = receive
        }

        func bind(_ binding: Binding, drainer: AmbientEchoReferenceFeed.Drainer) {
            if let input {
                input.validation.invalidate()
                resetAdaptation()
            }
            input = Input(binding, drainer: drainer, run: run)
            if pace == nil, let now = clock.now { pace = Pace(now: now) }
        }

        func tick() {
            guard let input, let now = clock.now, run.isRunning else { return }
            if pace == nil { pace = Pace(now: now) }
            expireSubmission(at: now, input: input)
            let slot = pace?.take(at: now)
            if let slot, slot.missed > 0 { input.breakContinuity(); resetAdaptation() }
            if input.poll(clock) { resetAdaptation() }
            guard run.isRunning else { return }
            if let slot { deliver(slot, input: input) }
            if run.isRunning, !busy, configuredLatency == nil, now >= nextConfigure,
               let stamp = input.configurationStamp {
                configure(at: now, stamp: stamp)
            }
        }

        private func deliver(_ slot: Pace.Slot, input: Input) {
            // Once delivery starts its sample origin cannot move, even if configuration is still pending.
            let offset = deliveryOffset ?? configuredLatency ?? 0
            deliveryOffset = offset
            let due = slot.sample - offset
            let mic = input.takeMicrophone(at: slot.sourceTime)
            guard !busy, let configuredLatency, let mic else {
                if firstSubmission != nil { input.breakContinuity(); resetAdaptation() }
                receive(unavailable(slot, due: due))
                return
            }
            let ticket = input.validation.ticket(mic.stamp)
            let (sample, overflow) = due.addingReportingOverflow(configuredLatency)
            guard !overflow, ticket.isCurrent, let pair = input.pair(mic, sample: sample), ticket.isCurrent else {
                if firstSubmission != nil { input.breakContinuity(); resetAdaptation() }
                receive(unavailable(slot, due: due))
                return
            }
            latency = configuredLatency
            busy = true
            inFlight = InFlight(slot: slot, due: due, generation: generation)
            let job = Submission(reference: pair.reference, capture: pair.capture, slot: slot, ticket: ticket)
            worker.submit(job, clock: clock) { [weak self] result in
                guard let self else { return }
                queue.async { [self] in completeSubmission(job, result: result) }
            }
        }

        private func expireSubmission(at now: UInt64, input: Input) {
            guard let flight = inFlight, now >= flight.slot.expires else { return }
            inFlight = nil
            receive(interrupted(flight, input: input))
        }

        private func completeSubmission(_ job: Submission, result: CancellerContext.Result?) {
            busy = false
            guard let input, let flight = inFlight, run.isRunning else { return }
            inFlight = nil
            guard let result, flight.generation == generation, job.slot.isOpen(on: clock), job.ticket.isCurrent
            else {
                if run.isRunning { receive(interrupted(flight, input: input)) }
                return
            }
            receive(checkedResult(result, flight: flight, job: job))
        }

        private func checkedResult(
            _ result: CancellerContext.Result, flight: InFlight, job: Submission
        ) -> Pending {
            if firstSubmission == nil { firstSubmission = job.capture.startSample }
            guard result.frame.startSample == flight.due, result.frame.format == AmbientFrameEchoCapture.format,
                  result.frame.samples.count == AmbientFrameEchoCapture.frameSamples else {
                job.ticket.validation.invalidate()
                resetAdaptation()
                return unavailable(flight.slot, due: flight.due)
            }
            guard let firstSubmission, flight.due >= firstSubmission, !result.diagnostics.requiresMasking else {
                let diagnostics = result.diagnostics.requiresMasking
                    ? result.diagnostics : EchoDiagnostics(state: .outputUnavailable)
                return unavailable(flight.slot, due: flight.due, diagnostics: diagnostics)
            }
            let delivery = Delivery(startSample: flight.due, outputLatencySamples: latency ?? 0,
                                    missedSlots: flight.slot.missed, revocation: job.ticket)
            return Pending(candidate: result.frame, delivery: delivery, diagnostics: result.diagnostics)
        }

        private func interrupted(_ flight: InFlight, input: Input) -> Pending {
            if flight.generation == generation {
                input.breakContinuity()
                resetAdaptation()
            }
            return unavailable(flight.slot, due: flight.due)
        }

        private func unavailable(
            _ slot: Pace.Slot, due: Int64, diagnostics: EchoDiagnostics = EchoDiagnostics(state: .outputUnavailable)
        ) -> Pending {
            let delivery = Delivery(startSample: due, outputLatencySamples: latency ?? configuredLatency ?? 0,
                                    missedSlots: slot.missed, revocation: nil)
            return Pending(candidate: nil, delivery: delivery, diagnostics: diagnostics)
        }

        private func configure(at now: UInt64, stamp: AmbientEchoReferenceFeed.Stamp) {
            busy = true
            workerNeedsReset = true
            let requested = generation
            let (retry, overflow) = now.addingReportingOverflow(Self.configureRetryNanoseconds)
            nextConfigure = overflow ? .max : retry
            worker.configure(expectedLatency: latency, run: run) { [weak self] negotiated in
                guard let self else { return }
                queue.async { [self] in
                    busy = false
                    if run.isRunning, requested == generation, input?.configurationStamp == stamp {
                        configuredLatency = negotiated
                    }
                }
            }
        }

        private func resetAdaptation() {
            if workerNeedsReset { worker.reset(); workerNeedsReset = false }
            generation &+= 1
            configuredLatency = nil
            firstSubmission = nil
            nextConfigure = 0
        }
    }

    private struct Pace {
        struct Slot: Sendable {
            let sample: Int64
            let sourceTime: UInt64
            let expires: UInt64
            let missed: UInt64

            func isOpen(on clock: Clock) -> Bool { clock.now.map { $0 < expires } ?? false }
        }

        private var sourceTime: UInt64
        private var sample: Int64 = 0
        init(now: UInt64) { sourceTime = now }

        func isDue(at now: UInt64) -> Bool {
            let staging = AmbientFrameEchoCapture.stagingNanoseconds
            return now >= staging && now - staging >= sourceTime
        }

        mutating func take(at now: UInt64) -> Slot? {
            let staging = AmbientFrameEchoCapture.stagingNanoseconds
            let tick = AmbientFrameEchoCapture.tickNanoseconds
            let width = Int64(AmbientFrameEchoCapture.frameSamples)
            guard isDue(at: now) else { return nil }
            let missed = (now - staging - sourceTime) / tick
            let elapsed = missed * tick
            let start = sourceTime + elapsed
            guard start <= UInt64.max - staging - tick,
                  missed < UInt64((Int64.max - sample) / width) else { return nil }
            let due = sample + Int64(missed) * width
            sourceTime = start + tick
            sample = due + width
            return Slot(sample: due, sourceTime: start, expires: start + staging + tick, missed: missed)
        }
    }
}

extension AmbientFrameEchoCapture {
    private final class Input {
        private static let alignmentTolerance: UInt64 = 1_000_000
        // For every sample in a retained 10 ms span, allow 20 µs for capture drift,
        // 21 µs for render drift, 32 µs for rounding and the remainder for timestamp quantization.
        private static let alignmentReserve: UInt64 = 75_000

        let validation: Validation
        private let binding: Binding
        private let drainer: AmbientEchoReferenceFeed.Drainer
        private let alignment: EchoCaptureAlignment?
        private var microphone = Normalizer()
        private var render = Normalizer()
        private var captureFrames: [Normalized] = []
        private var playoutTimes: [ClosedRange<UInt64>] = []
        private var previousStamp: AmbientEchoReferenceFeed.Stamp?
        private let capacity = 64

        init(_ binding: Binding, drainer: AmbientEchoReferenceFeed.Drainer, run: RunState) {
            self.binding = binding
            self.drainer = drainer
            validation = Validation(binding, run: run)
            let samples = capacity * AmbientFrameEchoCapture.frameSamples
            alignment = try? EchoCaptureAlignment(format: AmbientFrameEchoCapture.format, renderCapacity: samples,
                                                   captureCapacity: samples)
        }

        func breakContinuity() {
            validation.invalidate()
            alignment?.reset()
            lastAligned = nil
            microphone = Normalizer()
            render = Normalizer()
            captureFrames.removeAll(keepingCapacity: true)
            playoutTimes.removeAll(keepingCapacity: true)
        }

        var configurationStamp: AmbientEchoReferenceFeed.Stamp? {
            let stamp = binding.feed.stamp
            return isQualified(stamp) ? stamp : nil
        }

        private func isQualified(_ stamp: AmbientEchoReferenceFeed.Stamp) -> Bool {
            guard stamp.route == 1, !binding.feed.isRetired, binding.route?.isValid == true,
                  let timing = binding.timing, timing.route === binding.route,
                  timing.replyEngine == binding.captureEngine, stamp.admission != nil else { return false }
            return timing.uncertaintyNanoseconds <= Self.alignmentTolerance - Self.alignmentReserve
        }

        func poll(_ clock: Clock) -> Bool {
            let stamp = binding.feed.stamp
            let changed = previousStamp != stamp
            if changed { breakContinuity(); previousStamp = stamp }
            let mic = read(.microphone)
            let played = read(.render)
            guard isQualified(stamp) else {
                if !changed, microphone.hasAnchor || render.hasAnchor { breakContinuity() }
                return true
            }
            do {
                try store(mic.events, stamp: stamp, clock: clock, render: false)
                try store(played.events, stamp: stamp, clock: clock, render: true)
                validation.inspected(mic.publication, played.publication)
                return changed
            } catch {
                breakContinuity()
                return true
            }
        }

        func takeMicrophone(at sourceTime: UInt64) -> Normalized? {
            let tick = AmbientFrameEchoCapture.tickNanoseconds
            let expired = captureFrames.prefix { $0.time < sourceTime && sourceTime - $0.time >= tick }.count
            if expired > 0 {
                validation.invalidate()
                captureFrames.removeFirst(expired)
                // A prior capture observation cannot bridge a skipped block. The reference window starts fresh too.
                if lastAligned != nil { breakContinuity(); return nil }
            }
            guard let first = captureFrames.first, first.time <= sourceTime else { return nil }
            return captureFrames.removeFirst()
        }

        private var lastAligned: Int64?

        func pair(_ mic: Normalized, sample: Int64) -> (reference: EchoPCMFrame, capture: EchoPCMFrame)? {
            guard let alignment, let earliest = playoutTimes.first?.lowerBound,
                  let latest = playoutTimes.last?.upperBound, let proof = binding.timing,
                  covers(mic.footprint, within: earliest...latest, uncertainty: proof.uncertaintyNanoseconds)
            else { return nil }
            let frame = mic.frame
            // The native and delivery clocks can have distinct origins. Alignment uses contiguous normalized positions.
            if let lastAligned, lastAligned != frame.startSample {
                breakContinuity()
                return nil
            }
            lastAligned = frame.endSample
            switch try? alignment.alignCapture(frame, at: mic.time, generation: alignment.generation) {
            case .aligned(let reference, let capture):
                return (Self.reposition(reference, sample), Self.reposition(capture, sample))
            case .masked(_, _, .missingRenderHistory), .masked(_, _, .timingUnavailable):
                return nil
            default:
                breakContinuity()
                return nil
            }
        }

        private func covers(
            _ footprint: ClosedRange<UInt64>, within window: ClosedRange<UInt64>, uncertainty: UInt64
        ) -> Bool {
            // Include the alignment tolerance and the fractional host tick discarded by conversion.
            let alignmentAllowance = Self.alignmentTolerance + 1
            guard window.contains(footprint.lowerBound), window.contains(footprint.upperBound) else { return false }
            let margin = min(footprint.lowerBound - window.lowerBound, window.upperBound - footprint.upperBound)
            return margin >= alignmentAllowance && margin - alignmentAllowance >= uncertainty
        }

        private static func reposition(_ frame: EchoPCMFrame, _ sample: Int64) -> EchoPCMFrame {
            EchoPCMFrame(format: frame.format, startSample: sample, samples: frame.samples)
        }

        private func read(_ source: AmbientEchoReferenceFeed.Source)
            -> (events: [AmbientEchoTapRing.Event], publication: AmbientEchoTapRing.Publication?) {
            var events: [AmbientEchoTapRing.Event] = []
            let publication = drainer.drain(source) { events.append($0) }
            return (events, publication)
        }

        private func store(
            _ events: [AmbientEchoTapRing.Event], stamp: AmbientEchoReferenceFeed.Stamp, clock: Clock, render: Bool
        ) throws {
            for event in events {
                guard case .block(let block) = event else { throw Discontinuity.broken }
                guard let host = block.timing.hostTime else { throw Discontinuity.broken }
                guard block.stamp == stamp, stamp.route == 1, host >= binding.qualifiedAt else {
                    if render ? self.render.hasAnchor : microphone.hasAnchor { throw Discontinuity.broken }
                    continue
                }
                guard let time = clock.nanoseconds(host) else { throw Discontinuity.broken }
                if render {
                    for frame in try self.render.push(block, time: time, stamp: stamp) { try record(frame) }
                } else {
                    let frames = try microphone.push(block, time: time, stamp: stamp)
                    guard frames.count <= capacity - captureFrames.count else { throw Discontinuity.broken }
                    captureFrames.append(contentsOf: frames)
                }
            }
        }

        private func record(_ played: Normalized) throws {
            guard let alignment, let proof = binding.timing,
                  let start = Self.offset(played.time, by: proof.mixerToPlayoutNanoseconds),
                  let end = Self.offset(played.lastTime, by: proof.mixerToPlayoutNanoseconds),
                  start <= end else { throw Discontinuity.broken }
            if played.silent {
                try alignment.recordPlayoutSilence(startSample: played.frame.startSample,
                    sampleCount: played.frame.samples.count, at: start, generation: alignment.generation)
            } else {
                try alignment.recordPlayed(played.frame, at: start, generation: alignment.generation)
            }
            if playoutTimes.count == capacity { playoutTimes.removeFirst() }
            playoutTimes.append(start...end)
        }

        private static func offset(_ time: UInt64, by delta: Int64) -> UInt64? {
            let result = delta < 0 ? time.subtractingReportingOverflow(delta.magnitude)
                : time.addingReportingOverflow(delta.magnitude)
            return result.overflow ? nil : result.partialValue
        }
    }

    fileprivate enum Discontinuity: Error { case broken }

    fileprivate struct Normalized {
        let frame: EchoPCMFrame
        let stamp: AmbientEchoReferenceFeed.Stamp
        let time: UInt64
        let lastTime: UInt64
        let footprint: ClosedRange<UInt64>
        let silent: Bool
        var uncertainty: UInt64 = 0
    }

    private struct Normalizer {
        private var previous: NativePCM?
        private var phase = 0
        private var clock: EchoClockAlignment?
        private var samples: [Int16] = []
        private var position: Int64 = 0
        private var firstTime: UInt64 = 0
        private var firstFootprint: UInt64 = 0
        private var silent = true
        private var pendingEdge = false
        private var uncertainty: UInt64 = 0
        private(set) var origin: Int64?

        var hasAnchor: Bool { previous != nil }

        mutating func push(_ block: AmbientEchoTapRing.Block, time: UInt64,
                           stamp: AmbientEchoReferenceFeed.Stamp) throws -> [Normalized] {
            guard let pcm = NativePCM(block, time: time) else { throw Discontinuity.broken }
            if clock == nil { clock = EchoClockAlignment(sampleRate: pcm.format.rate) }
            try clock?.observe(.capture, sample: pcm.position, time: time)
            defer { previous = pcm }
            guard let previous else { return [] }
            guard pcm.format == previous.format, pcm.position == previous.end else { throw Discontinuity.broken }
            return interpolate(previous, next: pcm, stamp: stamp, causal: false)
        }

        mutating func pushAvailable(_ pcm: NativePCM, stamp: AmbientEchoReferenceFeed.Stamp) throws -> [Normalized] {
            if let previous {
                guard previous.format == pcm.format, previous.end == pcm.position else { throw Discontinuity.broken }
            } else {
                origin = pcm.position
                clock = EchoClockAlignment(sampleRate: pcm.format.rate)
            }
            try clock?.observe(.capture, sample: pcm.position, time: pcm.time)
            var frames: [Normalized] = []
            if pendingEdge, let previous {
                frames = interpolate(previous, next: pcm, stamp: stamp, causal: true)
            }
            previous = pcm
            frames += interpolate(pcm, next: nil, stamp: stamp, causal: true)
            return frames
        }

        /// Rational phase on the native sample grid. One following sample closes any footprint at the boundary.
        /// The following anchor also gives a measured period for every interpolated sample in this callback.
        private mutating func interpolate(
            _ previous: NativePCM, next: NativePCM?, stamp: AmbientEchoReferenceFeed.Stamp, causal: Bool
        ) -> [Normalized] {
            let scale = AmbientFrameEchoCapture.format.sampleRate
            let limit = previous.samples.count * scale
            let width = AmbientFrameEchoCapture.frameSamples
            let count = UInt64(previous.samples.count)
            let nominal = count * 1_000_000_000 / UInt64(previous.format.rate)
            let elapsed = causal ? nominal : (next?.time ?? previous.time) - previous.time
            var frames: [Normalized] = []
            pendingEdge = false
            while phase < limit {
                let index = phase / scale
                let fraction = phase % scale
                let crossesCallback = index + 1 == previous.samples.count && fraction != 0
                if crossesCallback, next == nil {
                    pendingEdge = true
                    return frames
                }
                let left = previous.samples[index]
                let following = min(index + 1, previous.samples.count - 1)
                let right = crossesCallback ? (next?.samples[0] ?? left) : previous.samples[following]
                let time = previous.time + elapsed * UInt64(phase) / UInt64(limit)
                if samples.isEmpty {
                    firstTime = time
                    firstFootprint = previous.time + elapsed * UInt64(index) / UInt64(previous.samples.count)
                }
                let value = (left * Double(scale - fraction) + right * Double(fraction)) / Double(scale)
                let end = index + (fraction == 0 ? 0 : 1)
                let lastElapsed = (elapsed * UInt64(end) + count - 1) / count
                if causal { uncertainty = max(uncertainty, (lastElapsed + 998) / 999 + 2) }
                samples.append(Int16(clamping: Int(value.rounded())))
                silent = silent && previous.silent && (!crossesCallback || next?.silent == true)
                if samples.count == width {
                    frames.append(finish(stamp: stamp, at: time, through: previous.time + lastElapsed))
                }
                phase += previous.format.rate
            }
            phase -= limit
            return frames
        }

        private mutating func finish(stamp: AmbientEchoReferenceFeed.Stamp, at time: UInt64, through last: UInt64)
            -> Normalized {
            let frame = EchoPCMFrame(format: AmbientFrameEchoCapture.format, startSample: position, samples: samples)
            let result = Normalized(frame: frame, stamp: stamp, time: firstTime, lastTime: time,
                                    footprint: firstFootprint...last, silent: silent, uncertainty: uncertainty)
            position += Int64(samples.count)
            samples.removeAll(keepingCapacity: true)
            silent = true
            uncertainty = 0
            return result
        }
    }

    fileprivate struct NativeFormat: Equatable {
        let rate: Int
        let channels: Int
        let flags: UInt32
        let bytesPerSample: Int
        let interleaved: Bool
        let floating: Bool

        init?(_ format: AudioStreamBasicDescription) {
            let flags = format.mFormatFlags
            let floating = flags & kAudioFormatFlagIsFloat != 0
            let interleaved = flags & kAudioFormatFlagIsNonInterleaved == 0
            let encoding = floating ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
            let layout = interleaved ? 0 : kAudioFormatFlagIsNonInterleaved
            let bytes = floating ? 4 : 2
            let channels = Int(format.mChannelsPerFrame)
            let stride = bytes * (interleaved ? channels : 1)
            let supportedRate = format.mSampleRate == 44_100 || format.mSampleRate == 48_000
            guard format.mFormatID == kAudioFormatLinearPCM, supportedRate,
                  flags == encoding | layout | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
                  (1...8).contains(channels), format.mBitsPerChannel == bytes * 8, format.mFramesPerPacket == 1,
                  format.mBytesPerFrame == stride, format.mBytesPerPacket == stride else { return nil }
            self.init(rate: Int(format.mSampleRate), channels: channels, flags: flags, bytes: bytes,
                      interleaved: interleaved, floating: floating)
        }

        private init(rate: Int, channels: Int, flags: UInt32, bytes: Int, interleaved: Bool, floating: Bool) {
            self.rate = rate
            self.channels = channels
            self.flags = flags
            bytesPerSample = bytes
            self.interleaved = interleaved
            self.floating = floating
        }

        func decode(_ planes: [[UInt8]], frames: Int) -> (samples: [Double], silent: Bool)? {
            let groups = interleaved ? channels : 1
            guard planes.count == channels / groups,
                  planes.allSatisfy({ $0.count == frames * groups * bytesPerSample }) else { return nil }
            let sampleCount = frames * groups
            var sums = Array(repeating: Double(0), count: frames)
            var silent = true
            for plane in planes {
                let valid = plane.withUnsafeBytes { bytes in
                    for index in 0..<sampleCount {
                        let value = amplitude(bytes, offset: index * bytesPerSample)
                        guard value.isFinite else { return false }
                        sums[index / groups] += value
                        silent = silent && value == 0
                    }
                    return true
                }
                guard valid else { return nil }
            }
            return (sums.map { $0 / Double(channels) }, silent)
        }

        private func amplitude(_ bytes: UnsafeRawBufferPointer, offset: Int) -> Double {
            if floating {
                let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                let value = Double(Float(bitPattern: bits))
                return value.isFinite ? min(1, max(-1, value)) * 32_768 : value
            }
            return Double(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
        }
    }

    fileprivate struct NativePCM {
        let format: NativeFormat
        let samples: [Double]
        let silent: Bool
        let time: UInt64
        let position: Int64
        let end: Int64

        init?(_ block: AmbientEchoTapRing.Block, time: UInt64) {
            let frames = Int(block.frameCount)
            guard let format = NativeFormat(block.format), block.timing.sampleRate == Double(format.rate),
                  let position = block.timing.sampleTime, (1...AmbientEchoTapRing.maximumFrames).contains(frames),
                  position <= Int64.max - Int64(frames), let pcm = format.decode(block.pcm, frames: frames) else {
                return nil
            }
            self.format = format
            samples = pcm.samples
            silent = pcm.silent
            self.time = time
            self.position = position
            end = position + Int64(frames)
        }
    }
}

/// An asynchronous processor that exposes ready PCM independently of capture submission.
/// The owner serializes submission and retirement. The reader returns available output without waiting.
public protocol LiveFrameEchoCanceller: FrameEchoCanceller {
    func configureForLive(format: EchoPCMFormat) throws(EchoCancellerError)
    func submit(capture: EchoPCMFrame) throws(EchoCancellerError)
    func readyReader() -> @Sendable (Range<Int64>) -> [EchoPCMFrame]
    func retireReady(in interval: Range<Int64>) throws(EchoCancellerError) -> [EchoPCMFrame]
}

#if os(macOS)
/// A single preference supplies the default to capture and Settings on first launch.
public final class MacAmbientEchoPreference: Sendable {
    public static let shared = MacAmbientEchoPreference(
        enabled: (UserDefaults.standard.object(forKey: key) as? Bool) ?? true,
        persist: { UserDefaults.standard.set($0, forKey: key) }
    )
    private static let key = "ambient.macEchoCancellationEnabled"

    private struct State {
        var enabled: Bool
        var revision: UInt64 = 0
    }

    private let state: Mutex<State>
    private let persist: @Sendable (Bool) -> Void
    @MainActor var onDisable: [UUID: @MainActor () -> Void] = [:]

    init(enabled: Bool, persist: @escaping @Sendable (Bool) -> Void = { _ in }) {
        state = Mutex(State(enabled: enabled))
        self.persist = persist
    }

    public var isEnabled: Bool { enabledRevision != nil }
    var enabledRevision: UInt64? { state.withLock { $0.enabled ? $0.revision : nil } }

    @MainActor public func setEnabled(_ enabled: Bool) {
        state.withLock {
            if $0.enabled != enabled { $0.revision &+= 1 }
            $0.enabled = enabled
        }
        if !enabled { onDisable.values.forEach { $0() } }
        persist(enabled)
    }
}

@MainActor
final class AmbientLiveEchoCapture {
    private let engine: AVAudioEngine
    private let routing: CaptureReplyRouting
    private let options: Options
    private let producer: AmbientLiveEchoProducer
    nonisolated let preference: MacAmbientEchoPreference
    private let activeBinding = Mutex<Binding?>(nil)
    private var binding: Binding? { activeBinding.withLock { $0 } }
    private var renderSetup: Task<Void, Never>?
    private var graph: Graph?

    init(engine: AVAudioEngine, routing: CaptureReplyRouting, guard echoGuard: AmbientReplyEchoGuard,
         options: Options) {
        self.engine = engine
        self.routing = routing
        self.options = options
        preference = options.preference
        producer = AmbientLiveEchoProducer(echoGuard: echoGuard, preference: options.preference,
                                           clock: options.clock, makeCanceller: options.makeCanceller)
    }

    isolated deinit { unbind() }

    struct TimingProvider: Sendable {
        let isCurrent: @Sendable () -> Bool
        let measure: @Sendable (MacAmbientEchoRoute.Qualification) -> AmbientFrameEchoCapture.TimingProof?
    }

    @MainActor struct Options {
        let preference: MacAmbientEchoPreference
        var capture: AudioEngineOperations = .live
        var nativeTap: AmbientEchoReferenceCapture.LiveRender.NativeTap = .live
        var qualify: @MainActor (AVAudioEngine) -> MacAmbientEchoRoute = MacAmbientEchoRoute.live
        var readTiming: @MainActor (AVAudioEngine) -> MacAmbientEchoOutputUnit.TimingSource? =
            MacAmbientEchoOutputUnit.TimingSource.live
        var storage: AmbientEchoTapRing.Storage = .live
        var clock: AmbientFrameEchoCapture.Clock = .host()
        let makeCanceller: @Sendable () -> (any LiveFrameEchoCanceller)?
    }
}

extension AmbientLiveEchoCapture {
    final class Revocation: Sendable {
        private let revoked = Atomic(false)
        var isCurrent: Bool { !revoked.load(ordering: .sequentiallyConsistent) }
        func revoke() { revoked.store(true, ordering: .sequentiallyConsistent) }
    }

    final class Selection: Sendable {
        struct Ready: Sendable {
            let read: @Sendable () -> [Int16]?
            let accepts: @Sendable () -> Bool
        }

        let deadline: ContinuousClock.Instant
        let permit: Revocation
        private let output = Mutex<Ready?>(nil)
        private let bypassed = Atomic(false)
        private let consumed = Atomic(false)
        private let enabled: @Sendable () -> Bool

        init(capturedAt: ContinuousClock.Instant, permit: Revocation, enabled: @escaping @Sendable () -> Bool) {
            self.enabled = enabled
            deadline = capturedAt.advanced(by: .milliseconds(AmbientLiveEchoCapture.holdMilliseconds))
            self.permit = permit
        }

        var holds: Bool { permit.isCurrent && !bypassed.load(ordering: .acquiring) && enabled() }
        var isConsumed: Bool { consumed.load(ordering: .acquiring) }
        func useFallback() { bypassed.store(true, ordering: .releasing) }
        func invalidate() { permit.revoke() }

        func publish(_ ready: Ready) {
            guard holds, !isConsumed else { return }
            output.withLock {
                if !isConsumed { $0 = ready }
            }
        }

        func take() -> (samples: [Int16], accepts: @Sendable () -> Bool)? {
            defer { consumed.store(true, ordering: .releasing) }
            guard holds, let acquired = output.withLockIfAvailable({ value in
                let ready = value
                value = nil
                return ready
            }), let ready = acquired, ready.accepts(), let samples = ready.read(), ready.accepts() else {
                return nil
            }
            return (samples, ready.accepts)
        }
    }

    struct Staged: Sendable {
        let source: AudioCaptureBuffer.Source?
        let decision: AmbientReplyEchoGuard.MaskDecision
        let raw: AudioCaptureBuffer?
        let selection: Selection?
        let reservation: Reservation?
    }

    final class StagingBudget: Sendable {
        fileprivate let frames = Atomic(0)

        func reserve(_ count: Int) -> Reservation? {
            let limit = Int(AmbientAudioFormat.maxPendingCaptureSeconds * Double(maximumNativeRate))
            guard frames.wrappingAdd(count, ordering: .relaxed).newValue <= limit else {
                frames.wrappingSubtract(count, ordering: .relaxed)
                return nil
            }
            return Reservation(budget: self, frames: count)
        }
    }

    final class Reservation: Sendable {
        private let budget: StagingBudget
        private let count: Int

        fileprivate init(budget: StagingBudget, frames: Int) {
            self.budget = budget
            count = frames
        }

        deinit { budget.frames.wrappingSubtract(count, ordering: .relaxed) }
    }

    fileprivate final class Binding: Sendable {
        let run: UUID
        let installation: UUID
        let admission: AudioCaptureAdmission
        let ending: AudioCaptureAdmission
        let lifetime = Revocation()
        let installedRender = Mutex<AmbientEchoReferenceCapture.LiveRender?>(nil)

        init(run: UUID, installation: UUID, admission: AudioCaptureAdmission, ending: AudioCaptureAdmission) {
            self.run = run
            self.installation = installation
            self.admission = admission
            self.ending = ending
        }

        var render: AmbientEchoReferenceCapture.LiveRender? { installedRender.withLock { $0 } }
    }

    @MainActor
    fileprivate final class Graph {
        let render: AmbientEchoReferenceCapture.LiveRender
        let binding: Binding
        let route: MacAmbientEchoRoute
        let qualification: MacAmbientEchoRoute.Qualification
        let attachment: Revocation
        let engine: ObjectIdentifier

        init(render: AmbientEchoReferenceCapture.LiveRender, binding: Binding, route: MacAmbientEchoRoute,
             qualification: MacAmbientEchoRoute.Qualification, attachment: Revocation, engine: ObjectIdentifier) {
            self.render = render
            self.binding = binding
            self.route = route
            self.qualification = qualification
            self.attachment = attachment
            self.engine = engine
        }

        nonisolated var isCurrent: Bool {
            binding.lifetime.isCurrent && attachment.isCurrent && qualification.isValid
        }
    }

    // Allow a callback at both ends of the hold and two producer ticks of scheduler margin.
    // The normalizer accepts even one native frame per callback, at up to 48 kHz.
    nonisolated static let holdMilliseconds = 100
    nonisolated static let refreshMilliseconds = 5
    private nonisolated static let maximumNativeRate = 48_000
    nonisolated static let stagingCapacity =
        (holdMilliseconds + 2 * refreshMilliseconds) * maximumNativeRate / 1_000 + 1

    func bind(run: UUID, installation: UUID, admission: AudioCaptureAdmission, ending: AudioCaptureAdmission) {
        activeBinding.withLock {
            $0 = Binding(run: run, installation: installation, admission: admission, ending: ending)
        }
        preference.onDisable[installation] = { [weak self] in self?.disable() }
        if preference.isEnabled { requestRender() }
    }

    func unbind() {
        if let binding { preference.onDisable.removeValue(forKey: binding.installation) }
        disable()
        activeBinding.withLock { $0 = nil }
    }

    private func disable() {
        let previous = binding
        previous?.lifetime.revoke()
        if let previous {
            activeBinding.withLock {
                $0 = Binding(run: previous.run, installation: previous.installation,
                             admission: previous.admission, ending: previous.ending)
            }
            let render = previous.installedRender.withLock {
                let render = $0
                $0 = nil
                return render
            }
            render?.close()
        }
        if let graph { closeGraph(graph) }
        renderSetup?.cancel()
        renderSetup = nil
        Task { [producer] in await producer.retireRevokedEpisode() }
    }
}

extension AmbientLiveEchoCapture {
    func consume(_ stream: AsyncStream<Staged>) {
        Task.detached { [weak self, producer] in
            for await input in stream {
                guard let self else { break }
                await producer.stage(input, owner: self)
            }
        }
    }

    private func requestRender() {
        guard renderSetup == nil, routing.echoAttachment?.isCurrent == true, options.capture.isRunning(engine),
              let binding else { return }
        renderSetup = Task { [weak self, producer, storage = options.storage] in
            let prepared = await producer.prepareRender(storage)
            guard let self, binding.lifetime.isCurrent, preference.isEnabled, routing.echoAttachment?.isCurrent == true,
                  options.capture.isRunning(engine) else { return }
            let render = AmbientEchoReferenceCapture.LiveRender.make(engine: engine, native: options.nativeTap,
                                                                     prepared: prepared)
            binding.installedRender.withLock { $0 = render }
        }
    }

    fileprivate nonisolated func captureBinding(for source: AudioCaptureBuffer.Source) -> Binding? {
        guard let binding = activeBinding.withLock({ $0 }), binding.run == source.run,
              binding.installation == source.installation, binding.lifetime.isCurrent else { return nil }
        return binding
    }

    fileprivate enum TimingAttempt {
        case unavailable
        case renderSetupFailed
        case available(MacAmbientEchoOutputUnit.TimingSource, Revocation)
    }

    fileprivate func timingSource(for binding: Binding) async -> TimingAttempt {
        guard binding.lifetime.isCurrent, preference.isEnabled else { return .unavailable }
        requestRender()
        guard let attempt = renderSetup else { return .unavailable }
        await attempt.value
        guard binding.lifetime.isCurrent else { return .unavailable }
        guard binding.render != nil else {
            // Let this reply fall back through its tail, then try again on a later eligible reply.
            renderSetup = nil
            return .renderSetupFailed
        }
        guard let attachment = routing.echoAttachment,
              attachment.isCurrent, options.capture.isRunning(engine), let timing = options.readTiming(engine)
        else { return .unavailable }
        return .available(timing, attachment)
    }

    fileprivate func prepareGraph(_ binding: Binding, attachment: Revocation) -> (Graph?, rejected: Bool) {
        guard binding.lifetime.isCurrent, let render = binding.render, routing.echoAttachment === attachment,
              attachment.isCurrent, options.capture.isRunning(engine) else { return (nil, false) }
        let route = options.qualify(engine)
        guard attachment.isCurrent, let qualification = route.takeSpeakerQualification() else {
            route.stopObserving()
            return (nil, true)
        }
        if let graph { closeGraph(graph) }
        let graph = Graph(render: render, binding: binding, route: route, qualification: qualification,
                          attachment: attachment, engine: ObjectIdentifier(engine))
        self.graph = graph
        return (graph, false)
    }

    fileprivate func closeGraph(_ graph: Graph) {
        guard self.graph === graph else { return }
        graph.route.stopObserving()
        self.graph = nil
    }
}

/// Owns the optional render consumer and every operation on the software canceller.
private actor AmbientLiveEchoProducer {
    private let queue = DispatchSerialQueue(label: "HailCore.AmbientLiveEcho", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let echoGuard: AmbientReplyEchoGuard
    private let preference: MacAmbientEchoPreference
    private let clock: AmbientFrameEchoCapture.Clock
    private let makeCanceller: @Sendable () -> (any LiveFrameEchoCanceller)?
    private var rejectedReply: UInt64?
    private var episode: Episode?
    private var refresh: Task<Void, Never>?

    init(echoGuard: AmbientReplyEchoGuard, preference: MacAmbientEchoPreference,
         clock: AmbientFrameEchoCapture.Clock, makeCanceller: @escaping @Sendable () -> (any LiveFrameEchoCanceller)?) {
        self.echoGuard = echoGuard
        self.preference = preference
        self.clock = clock
        self.makeCanceller = makeCanceller
    }

    func prepareRender(_ storage: AmbientEchoTapRing.Storage) -> AmbientEchoReferenceCapture.LiveRender.Prepared {
        .init(storage: storage)
    }

    func stage(_ input: AmbientLiveEchoCapture.Staged, owner: AmbientLiveEchoCapture) async {
        guard let source = input.source, let binding = owner.captureBinding(for: source) else {
            input.selection?.useFallback()
            return
        }
        let decision = input.decision
        if let episode, episode.policy.reply != decision.policy.reply { retireEpisode() }
        guard decision.current, decision.reason == .plainCapture else {
            if !decision.current || decision.reason != nil { failEpisode() }
            if episode == nil { binding.render?.drain { _ in } }
            return
        }
        guard let selection = input.selection, let buffer = input.raw,
              !binding.ending.isPaused, binding.admission.accepts(buffer.admissionEpoch),
              let revision = decision.policy.enablement, revision == preference.enabledRevision,
              decision.policy == echoGuard.echoPolicy, rejectedReply != decision.policy.reply,
              selection.holds else {
            input.selection?.useFallback()
            if let episode, episode.policy == decision.policy { failEpisode() }
            return
        }
        await stageEligible(buffer, binding: binding, selection: selection, owner: owner,
                            policy: decision.policy)
    }
}

extension AmbientLiveEchoProducer {
    private func stageEligible(
        _ buffer: AudioCaptureBuffer, binding: AmbientLiveEchoCapture.Binding,
        selection: AmbientLiveEchoCapture.Selection, owner: AmbientLiveEchoCapture,
        policy: AmbientReplyEchoGuard.EchoPolicy
    ) async {
        guard let source = buffer.echoSource,
              let episode = await qualify(policy, binding: binding, permit: selection.permit,
                                          owner: owner),
              let timeline = prepareTimeline(episode) else {
            selection.useFallback()
            binding.render?.drain { _ in }
            return
        }
        guard episode.permit === selection.permit, update(episode)
        else { selection.useFallback(); return }
        do {
            // An installation attempt alone is not evidence of valid timestamped render PCM.
            guard timeline.hasReference,
                  let span = try timeline.addCapture(buffer.pcmBuffer, timing: source.timing, clock: clock)
            else { selection.useFallback(); return }
            guard episode.pending.count < AmbientLiveEchoCapture.stagingCapacity
            else { throw EchoCancellerError.processingFailed }
            episode.pending.append(Pending(selection: selection, span: span, epoch: buffer.admissionEpoch))
            if publishReady(episode, timeline: timeline) { scheduleRefresh(owner) }
        } catch {
            failEpisode()
        }
    }

    private func scheduleRefresh(_ owner: AmbientLiveEchoCapture) {
        guard refresh == nil, episode?.pending.isEmpty == false else { return }
        refresh = Task { [weak self, weak owner] in
            try? await Task.sleep(for: .milliseconds(AmbientLiveEchoCapture.refreshMilliseconds))
            guard let self, let owner else { return }
            await self.refreshNow(owner)
        }
    }

    private func refreshNow(_ owner: AmbientLiveEchoCapture) {
        guard !Task.isCancelled else { return }
        refresh = nil
        if let episode, update(episode) { scheduleRefresh(owner) }
    }

    private func update(_ episode: Episode) -> Bool {
        guard episode.graph.isCurrent, episode.timing.isCurrent(),
              let timeline = episode.timeline, episode.permit.isCurrent,
              episode.policy == echoGuard.echoPolicy, preference.enabledRevision == episode.policy.enablement
        else { failEpisode(); return false }
        do {
            while let first = episode.pending.first, first.selection.isConsumed {
                // A missing frame belonging to this span latches masking through the tail.
                try timeline.submit(dueThrough: first.span.captureEnd)
                try timeline.retire(first.span)
                episode.pending.removeFirst()
            }
            try timeline.read(episode.graph.render, clock: clock)
            return publishReady(episode, timeline: timeline)
        } catch {
            failEpisode()
            return false
        }
    }

    private func publishReady(_ episode: Episode, timeline: AmbientFrameEchoCapture.LiveTimeline) -> Bool {
        do {
            try timeline.submit(dueThrough: nil)
            for index in episode.pending.indices {
                let item = episode.pending[index]
                guard episode.graph.binding.admission.accepts(item.epoch) else { failEpisode(); return false }
                guard item.publishedThrough != timeline.submittedThrough,
                      let read = timeline.reader(for: item.span) else { continue }
                publish(item, episode: episode, read: read, faults: timeline.renderFaults)
                episode.pending[index].publishedThrough = timeline.submittedThrough
            }
            return true
        } catch {
            failEpisode()
            return false
        }
    }

    private func publish(_ item: Pending, episode: Episode, read: @escaping @Sendable () -> [Int16]?,
                         faults: UInt64?) {
        let permit = episode.permit
        let policy = episode.policy
        let graph = episode.graph
        let epoch = item.epoch
        item.selection.publish(.init(read: read, accepts: { [echoGuard, preference] in
            permit.isCurrent && graph.isCurrent
                && graph.render.publication.faults == faults && echoGuard.echoPolicy == policy
                && preference.enabledRevision == policy.enablement && graph.binding.admission.accepts(epoch)
                && !graph.binding.ending.isPaused
        }))
    }

    private struct Pending {
        let selection: AmbientLiveEchoCapture.Selection
        let span: AmbientFrameEchoCapture.LiveSpan
        let epoch: UInt64
        var publishedThrough: Int64?
    }

    private func qualify(
        _ policy: AmbientReplyEchoGuard.EchoPolicy, binding: AmbientLiveEchoCapture.Binding,
        permit: AmbientLiveEchoCapture.Revocation, owner: AmbientLiveEchoCapture
    ) async -> Episode? {
        if let episode, episode.graph.binding === binding { return episode }
        retireEpisode()
        let attempt = await owner.timingSource(for: binding)
        if case .renderSetupFailed = attempt { rejectedReply = policy.reply }
        guard case .available(let source, let attachment) = attempt,
              let timing = MacAmbientEchoOutputUnit.timingProvider(source) else { return nil }
        let (graph, rejected) = await owner.prepareGraph(binding, attachment: attachment)
        if rejected { rejectedReply = policy.reply }
        guard let graph, graph.isCurrent, permit.isCurrent, timing.isCurrent() else { return nil }
        let episode = Episode(policy: policy, graph: graph, permit: permit, timing: timing, owner: owner)
        self.episode = episode
        return episode
    }

    private func prepareTimeline(_ episode: Episode) -> AmbientFrameEchoCapture.LiveTimeline? {
        if let timeline = episode.timeline { return timeline }
        let graph = episode.graph
        guard graph.isCurrent, episode.permit.isCurrent, let proof = episode.timing.measure(graph.qualification),
              graph.isCurrent, proof.replyEngine == graph.engine, proof.uncertaintyNanoseconds <= 925_000
        else { return nil }
        let render = episode.graph.render
        render.drain { _ in }
        let boundary = render.beginProof(clock: clock)
        let timeline = AmbientFrameEchoCapture.LiveTimeline(proof: proof, boundary: boundary,
                                                            makeCanceller: makeCanceller)
        episode.timeline = timeline
        return timeline
    }

    func retireRevokedEpisode() {
        if let episode, !episode.graph.binding.lifetime.isCurrent { failEpisode() }
    }

    private func failEpisode() {
        if let episode { rejectedReply = episode.policy.reply }
        retireEpisode()
    }

    private func retireEpisode() {
        refresh?.cancel()
        refresh = nil
        guard let episode else { return }
        self.episode = nil
        episode.permit.revoke()
        episode.timeline?.reset()
        Task { @MainActor [graph = episode.graph, weak owner = episode.owner] in owner?.closeGraph(graph) }
    }

    private final class Episode {
        let policy: AmbientReplyEchoGuard.EchoPolicy
        let graph: AmbientLiveEchoCapture.Graph
        let permit: AmbientLiveEchoCapture.Revocation
        let timing: AmbientLiveEchoCapture.TimingProvider
        weak var owner: AmbientLiveEchoCapture?
        var pending: [Pending] = []
        var timeline: AmbientFrameEchoCapture.LiveTimeline?

        init(policy: AmbientReplyEchoGuard.EchoPolicy, graph: AmbientLiveEchoCapture.Graph,
             permit: AmbientLiveEchoCapture.Revocation, timing: AmbientLiveEchoCapture.TimingProvider,
             owner: AmbientLiveEchoCapture) {
            self.permit = permit
            self.policy = policy
            self.graph = graph
            self.timing = timing
            self.owner = owner
        }
    }
}
#endif

#if os(macOS)
extension AmbientFrameEchoCapture {
    static func renderTapFrames(_ format: AVAudioFormat) -> AVAudioFrameCount? {
        guard let native = NativeFormat(format.streamDescription.pointee) else { return nil }
        let frames = (native.rate + 9) / 10
        return frames <= AmbientEchoTapRing.maximumFrames ? AVAudioFrameCount(frames) : nil
    }

    struct LiveSpan: Sendable {
        let normalized: Range<Int64>
        let native: Range<Int64>
        let origin: Int64
        let nativeRate: Int64

        var captureEnd: Int64 {
            let end = (native.upperBound - origin) * 16_000
            return end / nativeRate + (end % nativeRate == 0 ? 0 : 1)
        }

        init?(_ native: Range<Int64>, origin: Int64, rate: Int) {
            let (distance, overflow) = native.upperBound.subtractingReportingOverflow(origin)
            guard !overflow, distance > 0, distance < Int64.max / 16_000, native.lowerBound >= origin else {
                return nil
            }
            self.native = native
            self.origin = origin
            nativeRate = Int64(rate)
            let first = (native.lowerBound - origin) * 16_000 / nativeRate
            let last = (distance - 1) * 16_000
            normalized = first..<(last / nativeRate + (last % nativeRate == 0 ? 1 : 2))
        }

        func expand(_ samples: [Int64: Int16]) -> [Int16] {
            var pcm = [Int16](repeating: 0, count: native.count)
            var phase = (native.lowerBound - origin) * 16_000
            var offset = 0
            while offset < pcm.count {
                let index = phase / nativeRate
                let remainder = phase % nativeRate
                if let left = samples[index] {
                    if remainder == 0 {
                        pcm[offset] = left
                    } else if let right = samples[index + 1] {
                        let value = Int64(left) * (nativeRate - remainder) + Int64(right) * remainder
                        pcm[offset] = Int16(value / nativeRate)
                    }
                }
                phase += 16_000
                offset += 1
            }
            return pcm
        }

        static func apply(_ samples: [Int16], to buffer: AVAudioPCMBuffer) {
            guard samples.count == Int(buffer.frameLength),
                  let format = NativeFormat(buffer.format.streamDescription.pointee) else { return }
            let channels = format.interleaved ? format.channels : 1
            for plane in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                guard let data = plane.mData else { continue }
                if format.floating {
                    let output = data.assumingMemoryBound(to: Float.self)
                    for (index, sample) in samples.enumerated() {
                        for channel in 0..<channels { output[index * channels + channel] = Float(sample) / 32_768 }
                    }
                } else {
                    let output = data.assumingMemoryBound(to: Int16.self)
                    for (index, sample) in samples.enumerated() {
                        for channel in 0..<channels { output[index * channels + channel] = sample }
                    }
                }
            }
        }
    }

    fileprivate struct Playout {
        let frame: Normalized
        let time: ClosedRange<UInt64>

        func nearest(to target: UInt64) -> (Int16, UInt64) {
            let clamped = min(max(target, time.lowerBound), time.upperBound)
            let step = Double(time.upperBound - time.lowerBound) / Double(frame.frame.samples.count - 1)
            let index = Int((Double(clamped - time.lowerBound) / step).rounded())
            let estimated = time.lowerBound + UInt64((Double(index) * step).rounded())
            let difference = target >= estimated ? target - estimated : estimated - target
            return (frame.frame.samples[index], difference)
        }
    }

    final class LiveTimeline {
        private static let capacity = 64
        private let proof: TimingProof
        private let boundary: UInt64
        private let makeCanceller: @Sendable () -> (any LiveFrameEchoCanceller)?
        private var microphone = Normalizer()
        private var render = Normalizer()
        private var played: [Playout] = []
        private var pending: [Normalized] = []
        private var submitted: Range<Int64>?
        private var worker: (any LiveFrameEchoCanceller)?
        private var checkedFaults: UInt64?

        init(proof: TimingProof, boundary: UInt64, makeCanceller: @escaping @Sendable () -> (
            any LiveFrameEchoCanceller
        )?) {
            self.proof = proof
            self.boundary = boundary
            self.makeCanceller = makeCanceller
        }

        var hasReference: Bool { !played.isEmpty }
        var renderFaults: UInt64? { checkedFaults }
        var submittedThrough: Int64? { submitted?.upperBound }

        func read(_ input: AmbientEchoReferenceCapture.LiveRender, clock: Clock) throws {
            var events: [AmbientEchoTapRing.Event] = []
            let stamp = input.stamp
            let faults = input.publication.faults
            if let checkedFaults, checkedFaults != faults { throw Discontinuity.broken }
            input.drain { events.append($0) }
            for event in events {
                guard case .block(let block) = event else { throw Discontinuity.broken }
                guard block.stamp == stamp else { continue }
                guard let host = block.timing.hostTime else { throw Discontinuity.broken }
                guard host >= boundary else { continue }
                guard let time = clock.nanoseconds(host), let pcm = NativePCM(block, time: time)
                else { throw Discontinuity.broken }
                if !render.hasAnchor { try checkAnchor(pcm, clock: clock) }
                for frame in try render.pushAvailable(pcm, stamp: stamp) { try record(frame) }
            }
            checkedFaults = faults
        }

        func addCapture(_ buffer: AVAudioPCMBuffer, timing: AmbientEchoTapRing.Timing, clock: Clock) throws
            -> LiveSpan? {
            guard let host = timing.hostTime, let time = clock.nanoseconds(host) else { throw Discontinuity.broken }
            guard host >= boundary else { return nil }
            guard (1...AmbientEchoTapRing.maximumFrames).contains(Int(buffer.frameLength)),
                  NativeFormat(buffer.format.streamDescription.pointee) != nil else { throw Discontinuity.broken }
            let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let planes = buffers.compactMap { plane in
                plane.mData.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(plane.mDataByteSize))) }
            }
            guard planes.count == buffers.count else { throw Discontinuity.broken }
            let format = buffer.format.streamDescription.pointee
            let stamp = AmbientEchoReferenceFeed.Stamp(feed: captureID, admission: nil, route: 0)
            let block = AmbientEchoTapRing.Block(timing: timing, format: format, frameCount: buffer.frameLength,
                                               pcm: planes, stamp: nil)
            guard let pcm = NativePCM(block, time: time) else { throw Discontinuity.broken }
            let frames = try microphone.pushAvailable(pcm, stamp: stamp)
            guard frames.count <= Self.capacity - pending.count, let origin = microphone.origin,
                  let span = LiveSpan(pcm.position..<pcm.end, origin: origin, rate: pcm.format.rate)
            else { throw Discontinuity.broken }
            pending.append(contentsOf: frames)
            return span
        }

        func submit(dueThrough: Int64?) throws {
            if case .failed = worker?.diagnostics.state { throw EchoCancellerError.processingFailed }
            while let first = pending.first {
                if let reference = try reference(for: first) {
                    try send(first.frame, reference: reference)
                } else {
                    let due = dueThrough.map { first.frame.startSample < $0 } ?? false
                    guard due || isBeforeHistory(first) else { break }
                    if submitted != nil { throw Discontinuity.broken }
                }
                pending.removeFirst()
            }
        }

        func retire(_ span: LiveSpan) throws {
            // Both normalized neighbors of the last native sample can also bracket the next one.
            let edge = max(span.normalized.lowerBound, span.normalized.upperBound - 2)
            _ = try worker?.retireReady(in: span.normalized.lowerBound..<edge)
        }

        func reader(for span: LiveSpan) -> (@Sendable () -> [Int16]?)? {
            guard pending.first.map({ $0.frame.startSample >= span.captureEnd }) ?? true,
                  let worker, let policy = outputPolicy else { return nil }
            let read = worker.readyReader()
            return {
                let frames = read(span.normalized)
                guard let samples = try? policy.samples(for: span, frames: frames), !samples.isEmpty
                else { return nil }
                return span.expand(samples)
            }
        }

        private var outputPolicy: OutputPolicy? {
            guard let worker, let submitted else { return nil }
            return OutputPolicy(submitted: submitted, spread: worker.outputSpreadSamples,
                                lookbehind: worker.outputLookbehindSamples)
        }

        func reset() { worker?.reset() }

        private let captureID = UUID()
    }

    private struct OutputPolicy: Sendable {
        let submitted: Range<Int64>
        let spread: Int64
        let lookbehind: Int64

        func samples(for span: LiveSpan, frames: [EchoPCMFrame]) throws -> [Int64: Int16] {
            var samples: [Int64: Int16] = [:]
            for frame in frames {
                guard frame.format == AmbientFrameEchoCapture.format, frame.endSample != nil
                else { throw EchoCancellerError.invalidFrame }
                for (index, sample) in frame.samples.enumerated() {
                    let position = frame.startSample + Int64(index)
                    if span.normalized.contains(position), submitted.contains(position),
                       position - submitted.lowerBound >= spread, submitted.upperBound - position > lookbehind {
                        samples[position] = sample
                    }
                }
            }
            return samples
        }
    }
}

extension AmbientFrameEchoCapture.LiveTimeline {
    private func send(_ capture: EchoPCMFrame, reference: EchoPCMFrame) throws {
        if worker == nil {
            guard let instance = makeCanceller() else { throw EchoCancellerError.unregisteredImplementation }
            try instance.configureForLive(format: AmbientFrameEchoCapture.format)
            worker = instance
        }
        guard let worker, let end = capture.endSample,
              submitted == nil || submitted?.upperBound == capture.startSample
        else { throw AmbientFrameEchoCapture.Discontinuity.broken }
        try worker.render(reference: reference)
        try worker.submit(capture: capture)
        submitted = (submitted?.lowerBound ?? capture.startSample)..<end
    }

    private func checkAnchor(_ pcm: AmbientFrameEchoCapture.NativePCM, clock: AmbientFrameEchoCapture.Clock) throws {
        guard let anchor = proof.renderAnchor else { return }
        guard let sample = anchor.sampleTime, let host = anchor.hostTime, let time = clock.nanoseconds(host),
              anchor.sampleRate == Double(pcm.format.rate) else { throw AmbientFrameEchoCapture.Discontinuity.broken }
        let expected = (Double(pcm.position) - Double(sample)) * 1_000_000_000 / anchor.sampleRate
        let observed = Double(pcm.time) - Double(time)
        guard abs(expected) < 1_000_000_000, abs(observed - expected) <= abs(expected) * 0.001002 + 2
        else { throw AmbientFrameEchoCapture.Discontinuity.broken }
    }

    private func record(_ frame: AmbientFrameEchoCapture.Normalized) throws {
        let offset = proof.mixerToPlayoutNanoseconds
        guard let start = Self.offset(frame.time, by: offset),
              let end = Self.offset(frame.lastTime, by: offset), start < end,
              played.last.map({ $0.time.lowerBound < start && $0.time.upperBound < end }) ?? true
        else { throw AmbientFrameEchoCapture.Discontinuity.broken }
        if played.count == Self.capacity { played.removeFirst() }
        played.append(AmbientFrameEchoCapture.Playout(frame: frame, time: start...end))
    }

    private func isBeforeHistory(_ mic: AmbientFrameEchoCapture.Normalized) -> Bool {
        guard let start = played.first?.time.lowerBound else { return false }
        return mic.footprint.lowerBound < start + margin(for: mic)
    }

    private func reference(for mic: AmbientFrameEchoCapture.Normalized) throws -> EchoPCMFrame? {
        let margin = margin(for: mic)
        guard let start = played.first?.time.lowerBound, let end = played.last?.time.upperBound,
              mic.footprint.lowerBound >= start, mic.footprint.lowerBound - start >= margin,
              mic.footprint.upperBound <= end, end - mic.footprint.upperBound >= margin else { return nil }
        let width = mic.frame.samples.count
        var samples: [Int16] = []
        var index = 0
        var offset = 0
        while offset < width {
            let target = mic.time + (mic.lastTime - mic.time) * UInt64(offset) / UInt64(width - 1)
            while index + 1 < played.count, played[index + 1].time.lowerBound <= target { index += 1 }
            let (sample, difference) = nearest(to: target, index: index)
            guard difference <= 75_000, margin - 1_000_001 + difference <= 1_000_000
            else { throw AmbientFrameEchoCapture.Discontinuity.broken }
            samples.append(sample)
            offset += 1
        }
        return EchoPCMFrame(format: mic.frame.format, startSample: mic.frame.startSample, samples: samples)
    }

    private func nearest(to target: UInt64, index: Int) -> (Int16, UInt64) {
        let left = played[index].nearest(to: target)
        guard index + 1 < played.count else { return left }
        let right = played[index + 1].nearest(to: target)
        return left.1 <= right.1 ? left : right
    }

    private func margin(for mic: AmbientFrameEchoCapture.Normalized) -> UInt64 {
        let renderUncertainty = played.map(\.frame.uncertainty).max() ?? 0
        return 1_000_001 + proof.uncertaintyNanoseconds + mic.uncertainty + renderUncertainty
    }

    private static func offset(_ time: UInt64, by delta: Int64) -> UInt64? {
        let result = delta < 0 ? time.subtractingReportingOverflow(delta.magnitude)
            : time.addingReportingOverflow(delta.magnitude)
        return result.overflow ? nil : result.partialValue
    }
}
#endif
