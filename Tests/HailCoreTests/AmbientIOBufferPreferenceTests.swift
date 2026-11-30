import AVFAudio
import Foundation
import Testing
@testable import HailCore

@MainActor
@Suite struct AmbientIOBufferPreferenceTests {
    @Test func ambientCaptureRequestsAndRestoresThePreference() throws {
        let session = FakeIOBufferPreference()
        let engine = CountingEngineOperations()
        let capture = try ambientCapture(session: session, engine: engine)
        let stream = try capture.start()
        #expect(session.writes == [0.04])
        #expect(engine.running)

        capture.stop()
        #expect(session.writes == [0.04, 0.012])
        #expect(!engine.running)
        withExtendedLifetime(stream) {}
    }

    @Test func ambientStartFailureRestoresThePreference() throws {
        let session = FakeIOBufferPreference()
        let engine = CountingEngineOperations()
        engine.failNextStart = true
        let capture = try ambientCapture(session: session, engine: engine)
        do {
            _ = try capture.start()
            Issue.record("Expected the fake engine to reject startup")
        } catch {
            #expect(session.writes == [0.04, 0.012])
        }
    }

    @Test func overlappingAmbientRunsRestoreOnlyAfterTheLastOneStops() throws {
        let session = FakeIOBufferPreference()
        let firstEngine = CountingEngineOperations()
        let secondEngine = CountingEngineOperations()
        let first = try ambientCapture(session: session, engine: firstEngine)
        let second = try ambientCapture(session: session, engine: secondEngine)
        let firstStream = try first.start()
        let secondStream = try second.start()
        first.stop()
        #expect(!firstEngine.running && secondEngine.running)
        #expect(session.writes == [0.04])
        second.stop()
        #expect(session.writes == [0.04, 0.012])
        withExtendedLifetime((firstStream, secondStream)) {}
    }

    @Test func plainTalkLeavesThePreferenceAlone() throws {
        let session = FakeIOBufferPreference()
        let engine = CountingEngineOperations()
        let capture = capture(AVAudioEngine(), session: session, engine: engine)
        let stream = try capture.start()
        #expect(engine.running)
        capture.stop()
        #expect(session.writes.isEmpty)
        withExtendedLifetime(stream) {}
    }

    @Test func theStreamerAppliesThePreferenceToPlainCapture() async throws {
        let session = FakeIOBufferPreference()
        let engine = CountingEngineOperations()
        let capture = capture(AVAudioEngine(), session: session, engine: engine)
        let streamer = AmbientAudioStreamer(capture: capture, send: { _ in })
        try streamer.start()
        #expect(session.writes == [0.04])
        await streamer.stop()
        #expect(session.writes == [0.04, 0.012])
        #expect(engine.starts == 1 && !engine.running)
    }

    private func ambientCapture(
        session: FakeIOBufferPreference, engine: CountingEngineOperations
    ) throws -> any AudioCapturing {
        try AmbientReplyEchoGuard().ambientCapture(mode: .plain) {
            capture($0, session: session, engine: engine)
        }
    }

    private func capture(
        _ audioEngine: AVAudioEngine, session: FakeIOBufferPreference, engine: CountingEngineOperations
    ) -> AVAudioEngineCapture {
        let capture = AVAudioEngineCapture(
            engine: audioEngine, notificationCenter: NotificationCenter(), operations: engine.operations
        )
        capture.ambientIOBufferPreference = session.preference
        return capture
    }
}

@MainActor
private final class FakeIOBufferPreference {
    var writes: [TimeInterval] = []
    private var duration: TimeInterval = 0.012
    lazy var preference = AmbientCaptureIOBufferPreference(
        read: { [unowned self] in duration },
        write: { [unowned self] duration in
            writes.append(duration)
            self.duration = duration
        }
    )
}
