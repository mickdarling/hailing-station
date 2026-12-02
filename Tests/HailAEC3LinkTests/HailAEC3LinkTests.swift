import HailAEC3
import Testing

struct HailAEC3LinkTests {
    private let sampleRate: CInt = 16_000
    private let channels: CInt = 1

    private var silentFrame: [Int16] {
        Array(repeating: 0, count: Int(sampleRate / 100 * channels))
    }

    @Test func processesSilenceAndDestroysHandle() throws {
        var handle = hail_aec3_create(sampleRate, channels, nil)
        defer { hail_aec3_destroy(&handle) }
        try #require(handle != nil)

        let render = silentFrame
        let renderStatus = render.withUnsafeBufferPointer { frame in
            hail_aec3_process_render(handle, frame.baseAddress, frame.count)
        }
        #expect(renderStatus == HAIL_AEC3_OK)

        var capture = silentFrame
        let captureStatus = capture.withUnsafeMutableBufferPointer { frame in
            hail_aec3_process_capture(handle, frame.baseAddress, frame.count)
        }
        #expect(captureStatus == HAIL_AEC3_OK)
        #expect(hail_aec3_delay_ms(handle) >= 0 || hail_aec3_delay_ms(handle) == HAIL_AEC3_DELAY_UNAVAILABLE)

        hail_aec3_destroy(&handle)
        #expect(handle == nil)
    }

    @Test func rejectsWrongFrameSizeAndNullArguments() throws {
        var handle = hail_aec3_create(sampleRate, channels, nil)
        defer { hail_aec3_destroy(&handle) }
        try #require(handle != nil)

        var silence = silentFrame
        silence.withUnsafeMutableBufferPointer { frame in
            #expect(hail_aec3_process_render(handle, frame.baseAddress, frame.count - 1) == HAIL_AEC3_INVALID_FRAME)
            #expect(hail_aec3_process_capture(handle, frame.baseAddress, frame.count - 1) == HAIL_AEC3_INVALID_FRAME)
            #expect(hail_aec3_process_render(handle, nil, frame.count) == HAIL_AEC3_INVALID_ARGUMENT)
            #expect(hail_aec3_process_capture(handle, nil, frame.count) == HAIL_AEC3_INVALID_ARGUMENT)
        }
        #expect(hail_aec3_delay_ms(nil) == HAIL_AEC3_INVALID_ARGUMENT)
    }
}
