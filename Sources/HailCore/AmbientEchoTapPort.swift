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
    private static let slots = (0..<32).map { _ in Slot() }
    @MainActor private static var nextKey: UInt = 4

    private let slotAddress: Unmanaged<Slot>
    private let key: UInt

    @MainActor init(_ ring: AmbientEchoTapRing) throws {
        guard let slot = Self.slots.first(where: { $0.ring == nil }) else {
            throw AmbientEchoReferenceCapture.Error.tapCapacity
        }
        slotAddress = .passUnretained(slot)
        key = Self.nextKey
        Self.nextKey += 4
        slot.ring = .passRetained(ring)
        slot.state.store(key, ordering: .releasing)
    }

    /// One producer per tap. The atomic acquisition also rejects a stale or overlapping invocation.
    nonisolated func withRing(_ body: (borrowing AmbientEchoTapRing) -> Void) {
        let slot = slotAddress.takeUnretainedValue()
        guard slot.state.compareExchange(expected: key, desired: key | Self.active, ordering: .acquiring)
            .exchanged else { return }
        borrow(slot, body)
        slot.state.wrappingSubtract(Self.active, ordering: .releasing)
    }

    // End any temporary ownership of the ring before signalling the end of its use.
    @inline(never)
    private nonisolated func borrow(_ slot: Slot, _ body: (borrowing AmbientEchoTapRing) -> Void) {
        if let ring = slot.ring { body(ring.takeUnretainedValue()) }
    }

    @MainActor func close() {
        let slot = slotAddress.takeUnretainedValue()
        guard slot.state.load(ordering: .relaxed) & ~(Self.active | Self.closed) == key else { return }
        slot.state.bitwiseOr(Self.closed, ordering: .acquiringAndReleasing)
    }

    @MainActor func retire(schedule: @escaping Schedule = Self.scheduleOnMain) {
        let slot = slotAddress.takeUnretainedValue()
        let state = slot.state.load(ordering: .acquiring)
        guard state & ~Self.active == key | Self.closed else { return }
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
