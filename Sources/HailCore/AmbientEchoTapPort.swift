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
        beforeClaim: () -> Void = {}, afterClaim: () -> Void = {}, beforeRelease: () -> Void = {},
        _ body: (borrowing AmbientEchoTapRing) -> Void
    ) {
        withStampedRing(beforeClaim: beforeClaim, afterClaim: afterClaim, beforeRelease: beforeRelease) { ring, _ in
            body(ring)
        }
    }

    nonisolated func withStampedRing(
        beforeClaim: () -> Void = {}, afterClaim: () -> Void = {}, beforeRelease: () -> Void = {},
        _ body: (borrowing AmbientEchoTapRing, AmbientEchoReferenceFeed.Stamp?) -> Void
    ) {
        let slot = slotAddress.takeUnretainedValue()
        // The pin and key check share a total order with close and retirement.
        slot.callbacks.wrappingAdd(1, ordering: .sequentiallyConsistent)
        if slot.state.load(ordering: .sequentiallyConsistent) == key {
            borrow(slot) { ring in
                guard !ring.isClosed else { return }
                let stamp = ring.entryStamp()
                ring.withProducer(beforeClaim: beforeClaim, afterClaim: afterClaim, beforeRelease: beforeRelease) {
                    body($0, stamp)
                }
            }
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
        slot.ring?.takeUnretainedValue().close()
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
        var duringDrainCopy: (@Sendable () -> Void)?

        static let live = Self(allocate: {
            .allocate(byteCount: $0, alignment: MemoryLayout<UInt64>.alignment)
        }, release: { $0.deallocate() })
    }

    struct ProducerProgress {
        let end: UInt
        let trailingDrops: UInt64?
        let faults: UInt64?
    }

    /// The write cursor shares an atomic word with the completion flag and pending buffer gaps.
    struct Producer: ~Copyable {
        private let active: UInt64 = 1
        // Bit 0 is the claim, and the upper bits count drops for this generation.
        private let claimState = Atomic<UInt64>(0)
        let finished: UInt = 4
        let published = Atomic<UInt>(0)
        let bufferFaults = Atomic<UInt64>(0)
        var faults: UInt64 {
            bufferFaults.load(ordering: .sequentiallyConsistent)
                &+ (claimState.load(ordering: .sequentiallyConsistent) >> 1)
        }

        func withClaim(
            beforeClaim: () -> Void = {}, afterClaim: () -> Void = {}, beforeRelease: () -> Void = {},
            _ body: (UInt64) -> Void
        ) {
            let state = claimState.load(ordering: .sequentiallyConsistent)
            if state & active == 0 {
                let end = published.load(ordering: .sequentiallyConsistent)
                beforeClaim()
                let claim = claimState.compareExchange(
                    expected: state, desired: state | active, ordering: .sequentiallyConsistent
                )
                if claim.exchanged {
                    // A whole publication can intervene while the packed state goes idle to idle.
                    if published.load(ordering: .sequentiallyConsistent) == end {
                        afterClaim()
                        body(claim.original >> 1)
                        published.bitwiseOr(finished, ordering: .sequentiallyConsistent)
                        beforeRelease()
                        published.bitwiseAnd(~finished, ordering: .sequentiallyConsistent)
                    } else {
                        claimState.wrappingAdd(2, ordering: .sequentiallyConsistent)
                    }
                    claimState.bitwiseAnd(~active, ordering: .sequentiallyConsistent)
                    return
                }
            }
            claimState.wrappingAdd(2, ordering: .sequentiallyConsistent)
        }

        func snapshot() -> ProducerProgress {
            let buffers = bufferFaults.load(ordering: .sequentiallyConsistent)
            let end = published.load(ordering: .sequentiallyConsistent)
            let state = claimState.load(ordering: .sequentiallyConsistent)
            // An active claim can still publish PCM unless it has marked publication finished.
            let stable = (state & active == 0 || end & finished != 0)
                && published.load(ordering: .sequentiallyConsistent) == end
            let drops = state >> 1
            return ProducerProgress(end: end, trailingDrops: stable ? drops : nil,
                                    faults: stable ? buffers &+ drops : nil)
        }
    }
}
