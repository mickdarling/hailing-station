#if os(macOS)
import AudioToolbox
import Dispatch
import Testing
@testable import HailCore

@MainActor
@Suite struct MacAmbientEchoOutputUnitTests {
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
}

private struct CurrentDeviceInvocation: Sendable {
    let callback: AudioUnitPropertyListenerProc
    let key: Int

    func returnsOnNotifyingThread() -> Bool {
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            // The listener never dereferences the AudioUnit supplied by the notifier.
            if let context = UnsafeMutableRawPointer(bitPattern: key), let unit = AudioUnit(bitPattern: 1) {
                callback(context, unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0)
                returned.signal()
            }
        }
        return returned.wait(timeout: .now() + .seconds(3)) == .success
    }
}
#endif
