#if os(macOS)
// The bounded FIFO is private to this writer.
// swiftlint:disable file_length
import Darwin
import Foundation
import Synchronization

/// Bounded nonblocking stdin queue (#203); workers hold fd/state/exit only, never retain the child.
final class RightyoStdinWriter: Sendable {
    private struct State {
        weak var clip: OwnerClip?
        var queue = RightyoPrefixedQueue(), queued = 0, counters = RightyoChildProcess.Counters()
        var streamBytesWritten = 0, inFlightRemaining = 0
        var writing = false, closing = false, closed = false, abandoned = false, failed = false
        var acceptsInput: Bool { !closing && !failed }
    }
    private let input: Int32
    private let state = Mutex(State())
    private let exit: RightyoExitLatch
    private let clipStreamEnded = Mutex(false)
    private var clipStreamAlive: Bool { exit.value == nil && !clipStreamEnded.withLock { $0 } }
    private let timing: RightyoChildProcess.Timing
    private let onFailure: @Sendable () -> Void
    private let writer: DispatchQueue
    init(input: Int32, exit: RightyoExitLatch, timing: RightyoChildProcess.Timing,
         writer: DispatchQueue = DispatchQueue(label: "hailing.rightyo-child.stdin"),
         failed: @escaping @Sendable () -> Void = {}) {
        (self.input, self.exit, self.timing) = (input, exit, timing); onFailure = failed
        self.writer = writer
    }

    var counters: RightyoChildProcess.Counters { state.withLock { $0.counters } }
    /// The tail includes silence and the unfinished write. Later backlog eviction may leave a positioned off
    /// beyond the actual boundary, keeping some public samples private. A private launch awaiting its first
    /// started has admitted only public PCM since withdrawal, so it uses just the complete samples written.
    func samplePosition(atStartup: Bool) -> Int {
        state.withLock { state in
            let pending = atStartup ? 0 : state.inFlightRemaining + state.queued
            return (state.streamBytesWritten + pending) / 2
        }
    }
    func withhold(byteCount: Int, leadingSilenceBytes: Int, publicPCM: Bool = false) -> Bool {
        enqueue(Data(), byteCount: byteCount, leadingSilenceBytes: leadingSilenceBytes, publicPCM: publicPCM)
    }
    func write(_ pcm: Data, leadingSilenceBytes: Int = 0, publicPCM: Bool = false) -> Bool {
        enqueue(pcm, byteCount: pcm.count, leadingSilenceBytes: leadingSilenceBytes, publicPCM: publicPCM)
    }

    private func enqueue(_ pcm: Data, byteCount: Int, leadingSilenceBytes: Int, publicPCM: Bool) -> Bool {
        guard byteCount > 0, byteCount.isMultiple(of: 2), byteCount <= timing.backlogBytes,
              (0...AmbientGapFill.maxBytes).contains(leadingSilenceBytes),
              leadingSilenceBytes.isMultiple(of: AmbientGapFill.chunkBytes) else { return false }
        // One queue item keeps the silence and any following PCM together through eviction and drain.
        let chunk = leadingSilenceBytes == 0 ? pcm : Data(repeating: 0, count: leadingSilenceBytes) + pcm
        guard !chunk.isEmpty else { return state.withLock { $0.acceptsInput } }
        let (accepted, start) = state.withLock { state -> (Bool, Bool) in
            guard state.acceptsInput else { return (false, false) }
            state.queue.append(.init(data: chunk, at: DispatchTime.now().uptimeNanoseconds,
                                     silence: leadingSilenceBytes, publicPCM: publicPCM))
            state.queued += chunk.count
            // Only queued prefixes reserve space; taking or evicting the last one restores the PCM budget.
            while state.queued > timing.backlogBytes + state.queue.silenceAllowance { Self.dropOldest(&state) }
            defer { state.writing = true }
            return (true, !state.writing)
        }
        if start { writer.async { self.drain() } }
        return accepted
    }

    /// EOF after queued audio, or with `abandon` at once: pending audio is dropped and an in-flight write gives up.
    func close(abandon: Bool) {
        clipStreamEnded.withLock { $0 = true }
        state.withLock { state in
            state.clip?.discard(.streamChanged)
            state.closing = true
            if abandon { state.abandoned = true }
            if !state.writing, !state.closed { state.closed = true; Darwin.close(input) }
        }
    }

    private static func dropOldest(_ state: inout State) {
        let item = state.queue.removeFirst()
        state.queued -= item.data.count
        let dropped = item.data.count - item.silence
        state.counters.droppedChunks += 1
        state.counters.droppedBytes += dropped
    }
    private func drain() {
        while let item = next() {
            guard push(item) else {
                state.withLock { state in
                    state.inFlightRemaining = 0
                    fail(&state)
                    while !state.queue.isEmpty { Self.dropOldest(&state) }
                    (state.closing, state.writing) = (true, false)
                    if !state.closed { state.closed = true; Darwin.close(input) }
                }
                return
            }
        }
    }

    private func next() -> RightyoPrefixedQueue.Item? {
        state.withLock { state in
            let limit = UInt64(timing.backlogAge * 1e9), now = DispatchTime.now().uptimeNanoseconds
            while let first = state.queue.first, now - first.at > limit { Self.dropOldest(&state) }
            if state.abandoned { while !state.queue.isEmpty { Self.dropOldest(&state) } }
            guard !state.queue.isEmpty else {
                state.writing = false
                if state.closing, !state.closed { state.closed = true; Darwin.close(input) }
                return nil
            }
            let chunk = state.queue.removeFirst()
            state.queued -= chunk.data.count
            state.inFlightRemaining = chunk.data.count
            return chunk
        }
    }

    /// Every nonblocking write shares abandonment ownership; waiting chunks retain their original age.
    private func push(_ item: RightyoPrefixedQueue.Item) -> Bool {
        let chunk = item.data, at = item.at
        var offset = 0
        while offset < chunk.count {
            let result = writeOwned(item, offset: offset)
            guard let count = result else { return false }
            if count > 0 {
                offset += count
            } else if count < 0, errno == EINTR { continue } else {
                guard count < 0, errno == EAGAIN, exit.value == nil, !state.withLock({ $0.abandoned }) else {
                    return false
                }
                let age = DispatchTime.now().uptimeNanoseconds - at
                if offset.isMultiple(of: 2), age > UInt64(timing.backlogAge * 1e9) {
                    state.withLock {
                        $0.inFlightRemaining = 0
                        $0.counters.droppedChunks += 1
                        $0.counters.droppedBytes += chunk.count - max(offset, item.silence)
                    }
                    return true
                }
                var ready = pollfd(fd: input, events: Int16(POLLOUT), revents: 0)
                _ = poll(&ready, 1, 100)
            }
        }
        return true
    }

    // This fixed callback only revokes output/finishes its stream; it never re-enters the input writer.
    private func fail(_ current: inout State) {
        guard !current.failed else { return }
        clipStreamEnded.withLock { $0 = true }
        current.clip?.discard(.streamChanged)
        current.failed = true; onFailure()
    }

    private func writeOwned(_ item: RightyoPrefixedQueue.Item, offset: Int) -> Int? {
        let chunk = item.data
        return state.withLock { current in
            guard !current.abandoned, !current.closed, !current.failed else { return nil }
            let count = chunk.withUnsafeBytes {
                Darwin.write(input, $0.baseAddress?.advanced(by: offset), chunk.count - offset)
            }
            // Existing public counters describe real PCM only, even for a partial prefix write.
            if count > 0 {
                if item.publicPCM, clipStreamAlive { current.clip?.append(chunk, offset: offset, count: count) }
                current.streamBytesWritten += count
                current.inFlightRemaining -= count
                current.counters.writtenBytes += max(0, offset + count - max(offset, item.silence))
            }
            if count < 0, errno != EINTR, errno != EAGAIN {
                let saved = errno; fail(&current); errno = saved
            }
            return count
        }
    }
}

extension RightyoStdinWriter {
    func discardClip(_ reason: OwnerClip.Failure) { state.withLock { $0.clip?.discard(reason) } }

    /// A terminal event ends recording eligibility even while the stdout pipe is still open.
    func observeClipTerminal(_ event: RightyoInputEvent) {
        guard event.type == "session", event.phase != "started" else { return }
        endClipStream()
    }

    func endClipStream() {
        clipStreamEnded.withLock { $0 = true }
        discardClip(.streamChanged)
    }

    func startClip(_ clip: OwnerClip) -> Bool {
        state.withLock {
            guard $0.acceptsInput, clipStreamAlive else { return false }
            $0.clip = clip
            clip.start(ineligible: { [weak self] in self?.clipStreamAlive == true ? nil : .streamChanged })
            return true
        }
    }
}

/// FIFO metadata beside each PCM item; no-gap Data keeps its original storage. O(1) amortised removal.
private struct RightyoPrefixedQueue {
    struct Item {
        let data: Data
        let at: UInt64
        let silence: Int
        let publicPCM: Bool
    }
    private var items: [Item?] = [], head = 0
    private var prefixes: [Int: Int] = [:]
    var silenceAllowance: Int { prefixes.keys.max() ?? 0 } // At most 30 whole-slice prefix sizes.
    var isEmpty: Bool { head == items.count }
    var first: Item? { isEmpty ? nil : items[head] }
    mutating func append(_ item: Item) {
        items.append(item)
        if item.silence > 0 { prefixes[item.silence, default: 0] += 1 }
    }
    mutating func removeFirst() -> Item {
        guard let item = items[head] else { preconditionFailure("stdin slot already taken") }
        if item.silence > 0 {
            let remaining = (prefixes[item.silence] ?? 1) - 1
            prefixes[item.silence] = remaining == 0 ? nil : remaining
        }
        (items[head], head) = (nil, head + 1)
        if isEmpty { items.removeAll(keepingCapacity: true); head = 0 } else if head >= items.count - head {
            items.removeFirst(head); head = 0
        }
        return item
    }
}

#endif
