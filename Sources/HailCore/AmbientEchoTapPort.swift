import Dispatch
import Synchronization

/// The AVAudioNode blocks capture only an unmanaged slot address and installation key. Slots live for
/// the process, so a late invocation can test its key without touching freed or replacement storage.
struct AmbientEchoTapPort: Sendable {
    typealias Schedule = @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void

    private final class Slot: Sendable {
        let state = Atomic<UInt>(0)
        // Main actor writes only before publishing a key and after the closed slot drains.
        nonisolated(unsafe) var ring: Unmanaged<AmbientEchoTapRing>?
    }

    private static let active: UInt = 1
    private static let closed: UInt = 2
    private static let overlap: UInt = 4
    private static let flags = active | closed | overlap
    private static let slots = (0..<32).map { _ in Slot() }
    @MainActor private static var nextKey = flags + 1

    private let slotAddress: Unmanaged<Slot>
    private let key: UInt

    @MainActor init(_ ring: AmbientEchoTapRing) throws {
        guard let slot = Self.slots.first(where: { $0.ring == nil }) else {
            throw AmbientEchoReferenceCapture.Error.tapCapacity
        }
        slotAddress = .passUnretained(slot)
        key = Self.nextKey
        Self.nextKey += Self.flags + 1
        slot.ring = .passRetained(ring)
        slot.state.store(key, ordering: .releasing)
    }

    /// A concurrent invocation marks a loss only while this installation owns the slot.
    nonisolated func withRing(_ body: (borrowing AmbientEchoTapRing) -> Void) {
        let slot = slotAddress.takeUnretainedValue()
        guard acquire(slot) else { return }
        borrow(slot, body)

        // Keep the producer claim until the ring has a marker after the in-flight block.
        let finished = slot.state.compareExchange(expected: key | Self.active, desired: key, ordering: .releasing)
        if !finished.exchanged {
            let held = finished.original & (Self.active | Self.overlap)
            if held & Self.overlap != 0 { borrow(slot) { $0.markOverlap() } }
            slot.state.wrappingSubtract(held, ordering: .releasing)
        }
    }

    private nonisolated func acquire(_ slot: Slot) -> Bool {
        var state = key
        while state == key || state == key | Self.active {
            let idle = state == key
            let desired = state | (idle ? Self.active : Self.overlap)
            let result = slot.state.compareExchange(expected: state, desired: desired, ordering: .acquiring)
            if result.exchanged { return idle }
            state = result.original
        }
        return false
    }

    // End any temporary ownership of the ring before signalling the end of its use.
    @inline(never)
    private nonisolated func borrow(_ slot: Slot, _ body: (borrowing AmbientEchoTapRing) -> Void) {
        if let ring = slot.ring { body(ring.takeUnretainedValue()) }
    }

    @MainActor func close() {
        let slot = slotAddress.takeUnretainedValue()
        guard slot.state.load(ordering: .relaxed) & ~Self.flags == key else { return }
        slot.state.bitwiseOr(Self.closed, ordering: .acquiringAndReleasing)
    }

    @MainActor func retire(schedule: @escaping Schedule = Self.scheduleOnMain) {
        let slot = slotAddress.takeUnretainedValue()
        let state = slot.state.load(ordering: .acquiring)
        guard state & ~(Self.active | Self.overlap) == key | Self.closed else { return }
        if state & Self.active != 0 {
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
