#if STATION_UI_FIXTURES
import Foundation
import HailCore
import HailProtocol

extension StationScreenSeed {
    @MainActor static var requested: Self? {
        #if os(macOS) || targetEnvironment(simulator)
        #if os(macOS)
        guard Bundle.main.bundleIdentifier == "com.mickdarling.Hail-macOS-shell-tests" else { return nil }
        #endif
        return Self(arguments: ProcessInfo.processInfo.arguments,
                    shellEnabled: StationRedesignLaunch.flags.isOn(.shell))
        #else
        return nil
        #endif
    }
    @MainActor func resources() -> StationResources {
        let connections = HostConnectionStore(connector: StationSeedConnector(streamAudio: self == .sessionAudio))
        switch self {
        case .sessionAudio:
            connections.ambientController = AmbientListeningController(
                requestPermission: { true },
                makeStreamer: { AmbientAudioStreamer(capture: SessionSeedCapture(), send: $0) },
                releaseSession: {}, send: { _, _ in throw HostConnectionFailure.notReady }
            )
            return StationResources(connections: connections, player: StationSeedPlayer(completesPlayback: false))
        case .replayable, .captureSuppressed:
            return StationResources(connections: connections, player: StationSeedPlayer())
        default:
            return StationResources(connections: connections)
        }
    }
    @MainActor func prepare(_ store: HostConnectionStore) async {
        guard let url = URL(string: "ws://station.invalid"),
              let endpoint = try? HostEndpoint(id: StationUITestSeed.hostID, name: "Studio Mac", url: url) else {
            return
        }
        await store.upsert(endpoint)
        if self != .offline { await store.connect(endpoint.id) }
        if self == .destinations || self == .sessionAudio,
           let annex = try? HostEndpoint(id: "annex", name: "Annex Mac", url: url.appendingPathComponent("annex")) {
            await store.upsert(annex)
            await store.connect(annex.id)
        }
    }
    @MainActor func finishThread(in store: HostConnectionStore, playback: ReplyPlaybackController) {
        let host = StationUITestSeed.hostID
        let target = StationUITestSeed.targetID
        switch self {
        case .refused:
            let frame = Frame(timestamp: 1, target: target, source: target,
                              payload: .control(.error(code: .voiceRouteRefused,
                                                       message: "The session refused the request.", turn: nil)))
            store.ingestForUITesting(HostReplyEvent(endpointID: host, frame: frame))
        case .held, .replayable, .captureSuppressed:
            if self != .held { seedReplayAudio(in: playback) }
            let reply = ReplyDescriptor(id: UUID(), hostID: host, targetID: target)
            let frame = Frame(timestamp: 1, target: target, source: target,
                              payload: .text(TextPayload(text: "The reply text is available.", isFinal: true,
                                                         reply: reply)))
            let event = HostReplyEvent(endpointID: host, frame: frame)
            store.ingestForUITesting(event)
            playback.ingest(event)
            playback.togglePause()
            if self == .captureSuppressed { playback.beginCaptureSuppression() }
        case .sessionAudio:
            seedSessionAudio(in: store, playback: playback)
        case .ready, .offline, .destinations: break
        }
    }

    @MainActor private func seedSessionAudio(in store: HostConnectionStore, playback: ReplyPlaybackController) {
        let host = StationUITestSeed.hostID
        let target = StationUITestSeed.targetID
        guard let binding = store.ambientBinding(host: host, targetID: target) else { return }
        let reply = ReplyDescriptor(id: UUID(), hostID: host, targetID: target, audioStreamID: UUID())
        let audio = AudioPayload(codec: .pcm16, sampleRate: 24_000, channels: 1, sequence: 0,
                                 streamID: reply.audioStreamID, isFinal: true, bytes: Data([0, 0]), reply: reply)
        let frame = Frame(timestamp: 1, target: target, source: target, payload: .audio(audio))
        playback.ingest(HostReplyEvent(endpointID: host, frame: frame))
        Task { await store.ambientController?.turnOn(for: binding) }
    }

    /// The selected thread has only text. Replay belongs to the last spoken reply, from a different session.
    @MainActor private func seedReplayAudio(in playback: ReplyPlaybackController) {
        let host = StationUITestSeed.hostID
        let reply = ReplyDescriptor(id: UUID(), hostID: host, targetID: "other-session", audioStreamID: UUID())
        let audio = AudioPayload(codec: .pcm16, sampleRate: 24_000, channels: 1, sequence: 0,
                                 streamID: reply.audioStreamID, bytes: Data([0, 0]), reply: reply)
        let frame = Frame(timestamp: 1, target: reply.targetID, source: host, payload: .audio(audio))
        playback.ingest(HostReplyEvent(endpointID: host, frame: frame))
    }
}

/// Accept a replay only when it replaces the queue with the fixture's original buffers.
@MainActor
private final class StationSeedPlayer: ReplyAudioPlaying {
    private let completesPlayback: Bool
    private var scheduled: [AudioPayload] = []
    init(completesPlayback: Bool = true) { self.completesPlayback = completesPlayback }
    func schedule(_ payload: AudioPayload, onPlayed: (@MainActor @Sendable () -> Void)?) {
        scheduled.append(payload)
        if completesPlayback { Task { onPlayed?() } }
    }
    func replaceQueue(with payloads: [AudioPayload], onPlayed: (@MainActor @Sendable () -> Void)?) throws {
        guard !scheduled.isEmpty, payloads == scheduled else { throw ReplyAudioPlayerError.invalidBuffer }
        if completesPlayback { Task { onPlayed?() } }
    }
    func cancel() {}
    func pause() {}
    func resume() {}
    func setMuted(_ muted: Bool) {}
}

private struct StationSeedConnector: WebSocketConnecting {
    let streamAudio: Bool
    func open(url: URL, subprotocol: String) async throws -> any WebSocketTransport {
        guard url.host() == "station.invalid" else { throw HostConnectionFailure.notReady }
        return StationSeedSocket(streamAudio: streamAudio, holdPong: streamAudio && url.lastPathComponent == "annex")
    }
}

/// No network, microphone or application-input implementation. Only the selection handshake is supported.
private actor StationSeedSocket: WebSocketTransport {
    let streamAudio: Bool
    private var frames: [Data] = []
    private var waiting: CheckedContinuation<Data, any Error>?
    private var holdPong: Bool
    private var hasSelectedTarget = false
    private var closed = false
    init(streamAudio: Bool, holdPong: Bool) {
        self.streamAudio = streamAudio
        self.holdPong = holdPong
    }

    func send(_ data: Data) async throws {
        guard !closed, case .control(let control) = try FrameCoding.decode(data).payload else {
            throw HostConnectionFailure.notReady
        }
        let response: ControlPayload
        switch control {
        case .hello:
            let capabilities = ["select_target", PastedText.capability] + (streamAudio ? ["stream_audio"] : [])
            response = .hello(HelloInfo(versions: VersionNegotiation.supported,
                                        capabilities: capabilities, deviceName: "Studio Mac"))
        case .listTargets:
            response = .targets([
                TargetInfo(id: "tmux:ui-test-seed", kind: "tmux", name: "Workbench", alive: true),
                TargetInfo(id: "tmux:archive", kind: "tmux", name: "Archive", alive: false)
            ])
        case .ping(let nonce):
            #if os(iOS) && targetEnvironment(simulator)
            if holdPong, hasSelectedTarget, let fixture = StationSessionSwitchFixture.requested {
                holdPong = false
                try await fixture.waitForRelease()
                guard !closed else { throw HostConnectionFailure.notReady }
            }
            #endif
            response = .pong(nonce: nonce)
        case .select(let target) where target == "tmux:ui-test-seed":
            hasSelectedTarget = true
            return
        default: throw HostConnectionFailure.notReady
        }
        let frame = try FrameCoding.encode(Frame(timestamp: 1, source: "fixture", payload: .control(response)))
        if let waiting {
            self.waiting = nil
            waiting.resume(returning: frame)
        } else {
            frames.append(frame)
        }
    }

    func receive() async throws -> Data {
        guard !closed else { throw HostConnectionFailure.notReady }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }

    func close() {
        closed = true
        waiting?.resume(throwing: CancellationError())
        waiting = nil
        frames.removeAll()
    }
}

/// Holds Ambient open without emitting any microphone samples.
@MainActor
private final class SessionSeedCapture: AudioCapturing {
    private var continuation: AsyncStream<AudioCaptureBuffer>.Continuation?
    func start() -> AsyncStream<AudioCaptureBuffer> {
        let (stream, continuation) = AsyncStream<AudioCaptureBuffer>.makeStream()
        self.continuation = continuation
        return stream
    }
    func stop() { continuation?.finish() }
}
#endif
