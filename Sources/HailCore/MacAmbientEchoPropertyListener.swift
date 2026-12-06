#if os(macOS)
import AudioToolbox
import CoreAudio
import Dispatch
import Synchronization

/// Install and remove on the main actor. HAL can deliver the block on its notifying thread.
enum MacAmbientEchoPropertyListener {
    @MainActor static func live(
        object: AudioObjectID, selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> MacAmbientEchoRoute.Observe {
        { handler in
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
            let listener = callback(handler)
            guard AudioObjectAddPropertyListenerBlock(object, &address, nil, listener) == noErr else {
                throw CoachingSafetyError.unsafeOutput
            }
            return { _ = AudioObjectRemovePropertyListenerBlock(object, &address, nil, listener) }
        }
    }

    private nonisolated static func callback(_ handler: @escaping @Sendable () -> Void)
        -> AudioObjectPropertyListenerBlock {
        { @Sendable _, _ in handler() }
    }
}

/// Use an opaque value as the C listener context. An in-flight notification can outlive deregistration
/// without dereferencing freed memory or reaching a replacement registration.
enum AmbientEchoUnitListeners {
    typealias Operation = @MainActor (AudioUnitPropertyListenerProc, UnsafeMutableRawPointer?) -> OSStatus

    private final class Snapshot: Sendable {
        let handlers: [Int: @Sendable () -> Void]
        init(_ handlers: [Int: @Sendable () -> Void]) { self.handlers = handlers }
    }

    static let retirementCapacity = 32

    private struct Updates {
        var nextKey = 1
        var retired: [Snapshot] = []
        var queuedReclaims = 0

        init() { retired.reserveCapacity(retirementCapacity) }
    }

    private static let updates = Mutex(Updates())
    private static let snapshot = Atomic<UInt>(0)
    private static let readers = Atomic<Int>(0)
    private nonisolated static let changed: AudioUnitPropertyListenerProc = { @Sendable context, _, _, _, _ in
        notify(key: Int(bitPattern: context))
    }

    @MainActor static func observe(_ handler: @escaping @Sendable () -> Void, add: Operation,
                                   remove: @escaping Operation) throws -> (@MainActor () -> Void) {
        let key = try updates.withLock { state in
            reclaimIfIdle(&state)
            let registered = currentSnapshot()?.takeUnretainedValue().handlers.count ?? 0
            // An add can retire one snapshot. Reserve another for each live listener's removal,
            // including rollback if this add fails, even when a reader never returns.
            guard state.retired.count + registered + 2 <= retirementCapacity else {
                throw CoachingSafetyError.unsafeOutput
            }
            let key = state.nextKey
            state.nextKey += 1
            setHandler(handler, for: key, updates: &state)
            if add(changed, UnsafeMutableRawPointer(bitPattern: key)) == noErr { return key }
            setHandler(nil, for: key, updates: &state)
            throw CoachingSafetyError.unsafeOutput
        }
        return {
            updates.withLock { state in
                setHandler(nil, for: key, updates: &state)
                _ = remove(changed, UnsafeMutableRawPointer(bitPattern: key))
            }
        }
    }

    static var retirementState: (snapshots: Int, queuedReclaims: Int) {
        updates.withLock { ($0.retired.count, $0.queuedReclaims) }
    }

    private nonisolated static func notify(key: Int) {
        readers.wrappingAdd(1, ordering: .sequentiallyConsistent)
        defer { readers.wrappingSubtract(1, ordering: .sequentiallyConsistent) }
        let bits = snapshot.load(ordering: .sequentiallyConsistent)
        guard let pointer = UnsafeRawPointer(bitPattern: bits) else { return }
        Unmanaged<Snapshot>.fromOpaque(pointer).takeUnretainedValue().handlers[key]?()
    }

    // A reader announces itself before loading the pointer. In the same atomic order, a writer
    // replaces the pointer before checking for readers, so a zero count makes the old snapshot safe to release.
    private static func currentSnapshot() -> Unmanaged<Snapshot>? {
        UnsafeRawPointer(bitPattern: snapshot.load(ordering: .relaxed)).map(Unmanaged<Snapshot>.fromOpaque)
    }

    private static func setHandler(_ handler: (@Sendable () -> Void)?, for key: Int, updates: inout Updates) {
        let prior = currentSnapshot()
        var handlers = prior?.takeUnretainedValue().handlers ?? [:]
        guard handler != nil || handlers[key] != nil else { return }
        handlers[key] = handler
        let pointer = handlers.isEmpty ? 0 : UInt(bitPattern: Unmanaged.passRetained(Snapshot(handlers)).toOpaque())
        snapshot.store(pointer, ordering: .sequentiallyConsistent)
        if let prior { updates.retired.append(prior.takeRetainedValue()) }
        reclaimIfIdle(&updates)
        if !updates.retired.isEmpty && updates.queuedReclaims == 0 {
            scheduleReclaim(&updates)
        }
    }

    private static func reclaimIfIdle(_ updates: inout Updates) {
        if readers.load(ordering: .sequentiallyConsistent) == 0 && !updates.retired.isEmpty {
            updates.retired.removeAll(keepingCapacity: true)
        }
    }

    private static func scheduleReclaim(_ state: inout Updates) {
        state.queuedReclaims += 1
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(1)) {
            updates.withLock { state in
                state.queuedReclaims -= 1
                reclaimIfIdle(&state)
                if !state.retired.isEmpty { scheduleReclaim(&state) }
            }
        }
    }
}
#endif
