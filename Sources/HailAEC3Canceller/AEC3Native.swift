import HailAEC3
import HailCore

// Sendable call table allows tests to inject an ABI failure without corrupting a live handle.
struct AEC3NativeCalls: Sendable {
    var create: @Sendable (CInt, CInt) -> OpaquePointer? = { rate, channels in
        // NULL selects HAIL_AEC3_CONFIG_INIT: upstream suppressor, NS off, HPF off.
        hail_aec3_create(rate, channels, nil)
    }
    var render: @Sendable (OpaquePointer?, UnsafePointer<Int16>?, Int) -> CInt = hail_aec3_process_render
    var capture: @Sendable (OpaquePointer?, UnsafeMutablePointer<Int16>?, Int) -> CInt = hail_aec3_process_capture
    var delay: @Sendable (OpaquePointer?) -> CInt = hail_aec3_delay_ms
    var destroy: @Sendable (UnsafeMutablePointer<OpaquePointer?>?) -> Void = hail_aec3_destroy
}

final class AEC3Native {
    // Peak impulse offsets in the pinned archive, with default processing and silent render.
    // The C API's delay estimate describes render alignment and cannot supply this PCM offset.
    static let pcmLagSamples: [Int: Int64] = [16_000: 128, 32_000: 260, 48_000: 430]
    // Forward margin around the pinned default PCM impulse response, relative to its peak.
    static let pcmSpreadSamples: [Int: Int64] = [16_000: 160, 32_000: 640, 48_000: 480]

    private let calls: AEC3NativeCalls
    private var handle: OpaquePointer?

    init(format: EchoPCMFormat, calls: AEC3NativeCalls) throws(EchoCancellerError) {
        self.calls = calls
        handle = calls.create(CInt(format.sampleRate), CInt(format.channels))
        guard handle != nil else { throw .processingFailed }
    }

    deinit { calls.destroy(&handle) }

    func process(reference: [Int16], capture: inout [Int16]) throws(EchoCancellerError) -> UInt32? {
        let renderStatus = reference.withUnsafeBufferPointer { buffer in
            calls.render(handle, buffer.baseAddress, buffer.count)
        }
        guard renderStatus == HAIL_AEC3_OK else { throw .processingFailed }

        let captureStatus = capture.withUnsafeMutableBufferPointer { buffer in
            calls.capture(handle, buffer.baseAddress, buffer.count)
        }
        guard captureStatus == HAIL_AEC3_OK else { throw .processingFailed }

        let delay = calls.delay(handle)
        if delay == HAIL_AEC3_DELAY_UNAVAILABLE { return nil }
        guard delay >= 0 else { throw .processingFailed }
        return UInt32(delay)
    }
}
