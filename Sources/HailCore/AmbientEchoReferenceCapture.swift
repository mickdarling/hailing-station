import AVFAudio
import Foundation

/// One installation of the two taps. A restart publishes a new feed with a new generation.
final class AmbientEchoReferenceFeed: Sendable {
    enum Source { case microphone, render }

    let generation = UUID()
    fileprivate let microphone: AmbientEchoTapRing
    fileprivate let render: AmbientEchoTapRing

    init(storage: AmbientEchoTapRing.Storage = .live) {
        microphone = AmbientEchoTapRing(storage: storage)
        render = AmbientEchoTapRing(storage: storage)
    }

    /// Call from one non-reentrant, serialized consumer off the audio thread. Events belong to this feed's
    /// generation and preserve each tap's native format and timestamp validity. The consumer owns
    /// continuity, revocation, alignment, pairing, and availability decisions.
    func drain(_ source: Source, _ receive: (AmbientEchoTapRing.Event) -> Void) {
        switch source {
        case .microphone: microphone.drain(receive)
        case .render: render.drain(receive)
        }
    }
}

/// Enabled-only capture operations wrapper. The legacy mic tap still owns ambient forwarding.
/// A separate input branch ends at an audio sink and never connects microphone input to speaker output.
@MainActor
final class AmbientEchoReferenceCapture {
    typealias Sink = @MainActor (AmbientEchoReferenceFeed, MacAmbientEchoRoute) -> Void
    typealias Taps = (microphone: AudioEngineOperations.Tap, render: AudioEngineOperations.Tap)

    enum Error: Swift.Error { case tapCapacity, missingAudioFormat }

    struct Operations {
        var capture: AudioEngineOperations
        var install: @MainActor (AVAudioEngine, Taps) throws -> (@MainActor () -> Void)
        var qualify: @MainActor (AVAudioEngine) -> MacAmbientEchoRoute
        var makeFeed: @MainActor () -> AmbientEchoReferenceFeed
        var scheduleRetirement: AmbientEchoTapPort.Schedule

        @MainActor static let live = Self(
            capture: .live, install: AmbientEchoReferenceCapture.install, qualify: MacAmbientEchoRoute.live,
            makeFeed: { AmbientEchoReferenceFeed() }, scheduleRetirement: AmbientEchoTapPort.scheduleOnMain
        )
    }

    private struct Installation {
        let microphone: AmbientEchoTapPort
        let render: AmbientEchoTapPort
        let remove: @MainActor () -> Void
        var route: MacAmbientEchoRoute?
    }

    private let engine: AVAudioEngine
    private let sink: Sink
    private let operations: Operations
    private var installation: Installation?

    private init(engine: AVAudioEngine, sink: @escaping Sink, operations: Operations) {
        self.engine = engine
        self.sink = sink
        self.operations = operations
    }

    isolated deinit { if installation != nil { stop() } }

    static func make(engine: AVAudioEngine, sink: @escaping Sink, operations: Operations) -> AVAudioEngineCapture {
        let wrapper = Self(engine: engine, sink: sink, operations: operations)
        var capture = operations.capture
        capture.start = { _ in try wrapper.start() }
        capture.stop = { _ in wrapper.stop() }
        return AVAudioEngineCapture(engine: engine, notificationCenter: .default, operations: capture)
    }

    private func start() throws {
        let feed = operations.makeFeed()
        installation = try install(feed)
        try operations.capture.start(engine)
        let route = operations.qualify(engine)
        installation?.route = route
        sink(feed, route)
    }

    private func install(_ feed: AmbientEchoReferenceFeed) throws -> Installation {
        let microphone = try AmbientEchoTapPort(feed.microphone)
        do {
            let render = try AmbientEchoTapPort(feed.render)
            do {
                let remove = try operations.install(engine, (Self.callback(microphone), Self.callback(render)))
                return Installation(microphone: microphone, render: render, remove: remove)
            } catch {
                render.close()
                render.retire(schedule: operations.scheduleRetirement)
                throw error
            }
        } catch {
            microphone.close()
            microphone.retire(schedule: operations.scheduleRetirement)
            throw error
        }
    }

    private func stop() {
        let prior = installation
        installation = nil
        prior?.microphone.close()
        prior?.render.close()
        prior?.route?.stopObserving()
        operations.capture.stop(engine)
        prior?.remove()
        prior?.microphone.retire(schedule: operations.scheduleRetirement)
        prior?.render.retire(schedule: operations.scheduleRetirement)
    }

    private nonisolated static func callback(_ port: AmbientEchoTapPort) -> AudioEngineOperations.Tap {
        { buffer, time in
            port.withRing { $0.submit(buffer, timing: AmbientEchoTapRing.Timing(time)) }
        }
    }

    private static func install(engine: AVAudioEngine, taps: Taps) throws -> (@MainActor () -> Void) {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        let output = engine.mainMixerNode
        let outputFormat = output.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0,
              outputFormat.channelCount > 0, outputFormat.sampleRate > 0 else { throw Error.missingAudioFormat }

        let microphone = AVAudioMixerNode()
        let sink = silentSink()
        engine.attach(microphone)
        engine.attach(sink)
        engine.connect(input, to: microphone, format: inputFormat)
        engine.connect(microphone, to: sink, format: inputFormat)
        microphone.installTap(onBus: 0, bufferSize: 4_096, format: nil, block: taps.microphone)
        output.installTap(onBus: 0, bufferSize: 4_096, format: nil, block: taps.render)
        return {
            output.removeTap(onBus: 0)
            microphone.removeTap(onBus: 0)
            engine.detach(sink)
            engine.detach(microphone)
        }
    }

    private nonisolated static func silentSink() -> AVAudioSinkNode {
        AVAudioSinkNode { @Sendable _, _, _ in noErr }
    }
}
