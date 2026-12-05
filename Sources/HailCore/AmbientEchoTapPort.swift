import Dispatch
import Synchronization

/// The AVAudioNode blocks capture only an unmanaged slot address and installation keys. Slots live for
/// the process, so a late invocation can test its key without touching freed or replacement storage.
struct AmbientEchoTapPort: Sendable {
    typealias Schedule = @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void

    private final class Slot: Sendable {
        let state = Atomic<UInt>(0)
        let callbacks = Atomic<UInt>(0)
        // Main actor writes only before publishing a key and after the closed slot drains.
        nonisolated(unsafe) var ring: Unmanaged<AmbientEchoTapRing>?
    }

    private static let slots = (0..<32).map { _ in Slot() }
    @MainActor private static var nextKey: UInt = 2

    private let slotAddress: Unmanaged<Slot>
    private let key: UInt
    private let closedKey: UInt

    @MainActor init(_ ring: AmbientEchoTapRing) throws {
        guard let slot = Self.slots.first(where: { $0.ring == nil }) else {
            throw AmbientEchoReferenceCapture.Error.tapCapacity
        }
        slotAddress = .passUnretained(slot)
        key = Self.nextKey
        closedKey = key | 1
        Self.nextKey += 2
        slot.ring = .passRetained(ring)
        slot.state.store(key, ordering: .releasing)
    }

    /// Pin before checking the key so a rejected acquisition can record its drop safely.
    /// The nonescaping hooks let synthetic tests interleave callbacks at the claim boundaries.
    nonisolated func withRing(
        beforeClaim: () -> Void = {}, beforeRelease: () -> Void = {},
        _ body: (borrowing AmbientEchoTapRing) -> Void
    ) {
        let slot = slotAddress.takeUnretainedValue()
        // The pin and key check share a total order with close and retirement.
        slot.callbacks.wrappingAdd(1, ordering: .sequentiallyConsistent)
        if slot.state.load(ordering: .sequentiallyConsistent) == key {
            borrow(slot) { $0.withProducer(beforeClaim: beforeClaim, beforeRelease: beforeRelease, body) }
        }
        slot.callbacks.wrappingSubtract(1, ordering: .sequentiallyConsistent)
    }

    // End any temporary ownership of the ring before signalling the end of its use.
    @inline(never)
    private nonisolated func borrow(_ slot: Slot, _ body: (borrowing AmbientEchoTapRing) -> Void) {
        if let ring = slot.ring { body(ring.takeUnretainedValue()) }
    }

    @MainActor func close() {
        let slot = slotAddress.takeUnretainedValue()
        guard slot.state.load(ordering: .relaxed) == key else { return }
        slot.state.store(closedKey, ordering: .sequentiallyConsistent)
    }

    @MainActor func retire(schedule: @escaping Schedule = Self.scheduleOnMain) {
        let slot = slotAddress.takeUnretainedValue()
        guard slot.state.load(ordering: .relaxed) == closedKey else { return }
        if slot.callbacks.load(ordering: .sequentiallyConsistent) != 0 {
            schedule { retire(schedule: schedule) }
            return
        }
        let ring = slot.ring
        slot.ring = nil
        ring?.release()
    }

    @MainActor static func scheduleOnMain(_ tick: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1), execute: tick)
    }
}

extension AmbientEchoTapRing {
    struct Storage: Sendable {
        let allocate: @Sendable (Int) -> UnsafeMutableRawPointer
        let release: @Sendable (UnsafeMutableRawPointer) -> Void

        static let live = Self(allocate: {
            .allocate(byteCount: $0, alignment: MemoryLayout<UInt64>.alignment)
        }, release: { $0.deallocate() })
    }

    /// The write cursor shares an atomic word with the producer phases and pending buffer gaps.
    struct Producer: ~Copyable {
        private let active: UInt = 4
        private let writing: UInt = 8
        private let droppedCallbacks = Atomic<UInt64>(0)
        let published = Atomic<UInt>(0)
        let flags: UInt

        init() { flags = active | writing }

        func withClaim(beforeClaim: () -> Void, beforeRelease: () -> Void, _ body: (UInt64) -> Void) {
            let state = published.load(ordering: .sequentiallyConsistent)
            if state & active == 0 {
                beforeClaim()
                let claimed = published.compareExchange(
                    expected: state, desired: state | flags, ordering: .sequentiallyConsistent
                ).exchanged
                if claimed {
                    body(droppedCallbacks.load(ordering: .sequentiallyConsistent))
                    published.bitwiseAnd(~writing, ordering: .sequentiallyConsistent)
                    beforeRelease()
                    published.bitwiseAnd(~active, ordering: .sequentiallyConsistent)
                    return
                }
            }
            droppedCallbacks.wrappingAdd(1, ordering: .sequentiallyConsistent)
        }

        func snapshot() -> (end: UInt, trailingDrops: UInt64?) {
            let end = published.load(ordering: .sequentiallyConsistent)
            let drops = droppedCallbacks.load(ordering: .sequentiallyConsistent)
            // A trailing gap must follow any PCM already in flight. A queued block carries
            // its own watermark for drops that precede it.
            let stable = end & writing == 0 && published.load(ordering: .sequentiallyConsistent) == end
            return (end, stable ? drops : nil)
        }
    }
}
