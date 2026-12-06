#if os(macOS)
import AudioToolbox
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import HailCore

@MainActor
@Suite struct MacAmbientEchoOutputUnitTests {
    @Test func carry6And7NotifierRevokesHandedOverPairBeforeUnknownIsObserved() throws {
        var listener: CurrentDeviceInvocation?
        let route = MacAmbientEchoRoute.nativeQualification(binding: ({ 19 }, { handler in
            try AmbientEchoUnitListeners.observe(handler, add: { callback, context in
                listener = CurrentDeviceInvocation(callback: callback, key: Int(bitPattern: context))
                return noErr
            }, remove: { _, _ in noErr })
        }), observers: [], qualify: { _, _ in .roomSpeaker })
        let fixture = try FrameFixture(route: route)
        let pair = try fixture.ready()
        #expect(route.takeSpeakerQualification() == nil)
        let invocation = try #require(listener)
        let revokedOnNotifier = Atomic(false)
        let returned = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            guard invocation.invoke() else { return }
            revokedOnNotifier.store(!pair.delivery.allowsPCM, ordering: .sequentiallyConsistent)
            returned.signal()
        }
        #expect(returned.wait(timeout: .now() + .seconds(3)) == .success)
        let revoked = revokedOnNotifier.load(ordering: .sequentiallyConsistent)
        #expect(revoked)
        #expect(route.output == .unknown)
        #expect(pair.release().frame.samples.allSatisfy { $0 == 0 })
    }

    @Test func currentDeviceCallbackInvalidatesWhileRegistrationIsLocked() throws {
        var listener: CurrentDeviceInvocation?
        let route = MacAmbientEchoRoute.nativeQualification(binding: ({ 19 }, { handler in
            try AmbientEchoUnitListeners.observe(handler, add: { callback, context in
                listener = CurrentDeviceInvocation(callback: callback, key: Int(bitPattern: context))
                return noErr
            }, remove: { _, _ in noErr })
        }), observers: [], qualify: { _, _ in .roomSpeaker })
        try #require(route.output == .roomSpeaker)
        let invocation = try #require(listener)

        let remove = try AmbientEchoUnitListeners.observe({}, add: { _, _ in
            #expect(invocation.returnsOnNotifyingThread()) // This synthetic add still owns the registration lock.
            #expect(route.output == .unknown)
            return noErr
        }, remove: { _, _ in noErr })
        remove()
    }

    @Test func removedListenerCannotReachReplacementQualification() throws {
        var listener: CurrentDeviceInvocation?
        let initial = MacAmbientEchoRoute.nativeQualification(binding: ({ 19 }, { handler in
            try AmbientEchoUnitListeners.observe(handler, add: { callback, context in
                listener = CurrentDeviceInvocation(callback: callback, key: Int(bitPattern: context))
                return noErr
            }, remove: { _, _ in noErr })
        }), observers: [], qualify: { _, _ in .roomSpeaker })
        let stale = try #require(listener)
        initial.stopObserving()
        let fresh = MacAmbientEchoRoute.nativeQualification(binding: ({ 19 }, { handler in
            try AmbientEchoUnitListeners.observe(handler, add: { _, _ in noErr }, remove: { _, _ in noErr })
        }), observers: [], qualify: { _, _ in .roomSpeaker })
        #expect(stale.returnsOnNotifyingThread())
        #expect(fresh.output == .roomSpeaker)
    }

    @Test func stalledReaderBoundsRetirementAndReclamationResumesWhenItReturns() async throws {
        let probeIsRetained = try saturateRetirementWithStalledReader()
        try await expectRetirementIdle()
        #expect(!probeIsRetained())
        let recovered = try AmbientEchoUnitListeners.observe({}, add: { _, _ in noErr }, remove: { _, _ in noErr })
        recovered()
    }

    private func saturateRetirementWithStalledReader() throws -> () -> Bool {
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        var listener: CurrentDeviceInvocation?
        let remove = try AmbientEchoUnitListeners.observe({
            entered.signal()
            #expect(resume.wait(timeout: .now() + .seconds(10)) == .success)
        }, add: { callback, context in
            listener = CurrentDeviceInvocation(callback: callback, key: Int(bitPattern: context))
            return noErr
        }, remove: { _, _ in noErr })
        var removed = false
        defer {
            resume.signal()
            if !removed { remove() }
        }
        let invocation = try #require(listener)
        startEchoTapTestThread {
            defer { returned.signal() }
            invocation.invoke()
        }
        try #require(entered.wait(timeout: .now() + .seconds(3)) == .success)

        let probeIsRetained = try retireProbe()
        try exerciseRegistrationCapacity()
        remove()
        removed = true
        let pending = AmbientEchoUnitListeners.retirementState
        #expect(pending.snapshots <= AmbientEchoUnitListeners.retirementCapacity)
        #expect(pending.queuedReclaims == 1 && probeIsRetained())

        resume.signal()
        try #require(returned.wait(timeout: .now() + .seconds(3)) == .success)
        return probeIsRetained
    }

    private func exerciseRegistrationCapacity() throws {
        let capacity = AmbientEchoUnitListeners.retirementCapacity
        var admitted = 0
        var refused = 0
        for _ in 0..<(capacity * 4) {
            do {
                let remove = try AmbientEchoUnitListeners.observe({}, add: { _, _ in noErr }, remove: { _, _ in noErr })
                admitted += 1
                remove()
            } catch CoachingSafetyError.unsafeOutput {
                refused += 1
            }
            let pending = AmbientEchoUnitListeners.retirementState
            #expect(pending.snapshots <= capacity)
            #expect(pending.queuedReclaims == 1)
        }
        #expect(admitted > 0 && refused > 0)
    }

    private func retireProbe() throws -> () -> Bool {
        let probe = RetirementProbe()
        let remove = try AmbientEchoUnitListeners.observe({ withExtendedLifetime(probe) {} },
                                                          add: { _, _ in noErr }, remove: { _, _ in noErr })
        remove()
        return { [weak probe] in probe != nil }
    }

    private func expectRetirementIdle() async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while AmbientEchoUnitListeners.retirementState.queuedReclaims > 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending = AmbientEchoUnitListeners.retirementState
        #expect(pending.queuedReclaims == 0 && pending.snapshots == 0)
    }
}

private final class RetirementProbe: Sendable {}

private struct CurrentDeviceInvocation: Sendable {
    let callback: AudioUnitPropertyListenerProc
    let key: Int

    func returnsOnNotifyingThread() -> Bool {
        let returned = DispatchSemaphore(value: 0)
        startEchoTapTestThread {
            if invoke() { returned.signal() }
        }
        return returned.wait(timeout: .now() + .seconds(3)) == .success
    }

    @discardableResult func invoke() -> Bool {
        // The listener never dereferences the AudioUnit supplied by the notifier.
        guard let context = UnsafeMutableRawPointer(bitPattern: key), let unit = AudioUnit(bitPattern: 1) else {
            return false
        }
        callback(context, unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0)
        return true
    }
}
#endif
