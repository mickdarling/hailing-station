#if STATION_UI_FIXTURES
import HailCore

/// Holds Ambient open without emitting any microphone samples.
@MainActor
final class SessionSeedCapture: AudioCapturing {
    private var continuation: AsyncStream<AudioCaptureBuffer>.Continuation?

    func start() -> AsyncStream<AudioCaptureBuffer> {
        let (stream, continuation) = AsyncStream<AudioCaptureBuffer>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() { continuation?.finish() }
}
#endif
