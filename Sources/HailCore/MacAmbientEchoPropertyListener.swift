#if os(macOS)
import CoreAudio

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
#endif
