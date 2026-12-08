import AVFAudio
import Foundation
import Synchronization

// swiftlint:disable file_length

/// One installation of the two taps. A restart publishes a new feed with a new generation.
final class AmbientEchoReferenceFeed: Sendable {
    enum Source { case microphone, render }

    struct Drainer: Sendable {
        fileprivate let feed: AmbientEchoReferenceFeed

        func drain(_ source: Source, _ receive: (AmbientEchoTapRing.Event) -> Void) -> AmbientEchoTapRing.Publication? {
            feed.ringDrainer(source).drain(receive)
        }
    }

    struct Stamp: Equatable, Sendable {
        let feed: UUID
        let admission: UInt64?
        let route: UInt64
    }

    /// Set up before the ports publish their keys. Tap entry reads only preallocated storage and atomics.
    final class Ingress: Sendable {
        let generation = UUID()
        let route = Atomic<UInt64>(0)
        nonisolated(unsafe) var admission: AudioCaptureAdmission.EpochSnapshot?
        nonisolated(unsafe) var endingAdmission: AudioCaptureAdmission.EpochSnapshot?
        nonisolated(unsafe) var delivered: DeliveredBuffers?

        func stamp() -> Stamp {
            let epoch = route.load(ordering: .sequentiallyConsistent)
            let open = endingAdmission == nil || endingAdmission?.openEpoch != nil
            return Stamp(feed: generation, admission: open ? admission?.openEpoch : nil, route: epoch)
        }
    }

    let ingress = Ingress()
    var generation: UUID { ingress.generation }
    private enum Consumer { case legacySink, frameOwner }
    private let consumer = Mutex<Consumer?>(nil)
    private let microphone: AmbientEchoTapRing.Drainer
    private let render: AmbientEchoTapRing.Drainer

    init(storage: AmbientEchoTapRing.Storage = .live) {
        microphone = AmbientEchoTapRing.makeFeedRing(storage: storage, ingress: ingress, countsDelivery: true)
        render = AmbientEchoTapRing.makeFeedRing(storage: storage, ingress: ingress)
    }

    var stamp: Stamp { ingress.stamp() }
    var isRetired: Bool { stamp.route == 2 || microphone.ring.isClosed || render.ring.isClosed }

    @MainActor func retire() { ingress.route.store(2, ordering: .sequentiallyConsistent) }

    @MainActor func qualify(at clock: AmbientFrameEchoCapture.Clock) -> UInt64 {
        ingress.route.store(1, ordering: .sequentiallyConsistent)
        // Bound the sample-time cut after publishing the ingress epoch.
        return clock.ticks()
    }

    func publication(_ source: Source) -> AmbientEchoTapRing.Publication { ring(source).publication }

    /// A feed is bound for its lifetime. A restart installs a new pair of rings.
    func bindDrainer() -> Drainer? {
        claim(.frameOwner) ? Drainer(feed: self) : nil
    }

    fileprivate func bindLegacySink() -> Bool { claim(.legacySink) }

    private func claim(_ role: Consumer) -> Bool {
        consumer.withLock { owner in
            guard owner == nil else { return false }
            owner = role
            return true
        }
    }

    /// The S3a sink drains owned native PCM off the audio thread through its existing feed API.
    @discardableResult
    func drain(_ source: Source, _ receive: (AmbientEchoTapRing.Event) -> Void) -> AmbientEchoTapRing.Publication? {
        guard consumer.withLock({ $0 == .legacySink }) else { return nil }
        return ringDrainer(source).drain(receive)
    }

    func ring(_ source: Source) -> AmbientEchoTapRing { ringDrainer(source).ring }

    private func ringDrainer(_ source: Source) -> AmbientEchoTapRing.Drainer {
        switch source {
        case .microphone: microphone
        case .render: render
        }
    }
}

#if os(macOS)
extension AmbientEchoReferenceCapture {
    @MainActor
    final class LiveRender {
        typealias Install = @MainActor (AVAudioEngine, @escaping AudioEngineOperations.Tap) throws
            -> (@MainActor () -> Void)?

        private let ingress: AmbientEchoReferenceFeed.Ingress
        private let drainer: AmbientEchoTapRing.Drainer
        private let port: AmbientEchoTapPort
        private let remove: @MainActor () -> Void

        var publication: AmbientEchoTapRing.Publication { drainer.ring.publication }
        var stamp: AmbientEchoReferenceFeed.Stamp { ingress.stamp() }

        private init(ingress: AmbientEchoReferenceFeed.Ingress, drainer: AmbientEchoTapRing.Drainer,
                     port: AmbientEchoTapPort, remove: @escaping @MainActor () -> Void) {
            self.ingress = ingress
            self.drainer = drainer
            self.port = port
            self.remove = remove
        }

        static func make(engine: AVAudioEngine, install: Install, storage: AmbientEchoTapRing.Storage) -> LiveRender? {
            let ingress = AmbientEchoReferenceFeed.Ingress()
            let drainer = AmbientEchoTapRing.makeFeedRing(storage: storage, ingress: ingress)
            guard let port = try? AmbientEchoTapPort(drainer.ring) else { return nil }
            if let remove = try? install(engine, AmbientEchoReferenceCapture.callback(port)) {
                return LiveRender(ingress: ingress, drainer: drainer, port: port, remove: remove)
            }
            port.close()
            port.retire(schedule: AmbientEchoTapPort.scheduleOnMain)
            return nil
        }

        func beginProof(clock: AmbientFrameEchoCapture.Clock) -> UInt64 {
            let epoch = ingress.route.load(ordering: .relaxed)
            ingress.route.store(epoch &+ 1, ordering: .sequentiallyConsistent)
            return clock.ticks()
        }

        func drain(_ receive: (AmbientEchoTapRing.Event) -> Void) { _ = drainer.drain(receive) }

        func close() {
            port.close()
            remove()
            port.retire(schedule: AmbientEchoTapPort.scheduleOnMain)
        }

        /// The private ambient graph has one installer for this bus, with removal owned by LiveRender.
        static func install(_ engine: AVAudioEngine, tap: @escaping AudioEngineOperations.Tap) throws
            -> (@MainActor () -> Void)? {
            guard engine.isRunning, !engine.isInManualRenderingMode else { return nil }
            let mixer = engine.mainMixerNode
            guard mixer.engine === engine, mixer.numberOfOutputs > 0 else { return nil }
            let connections = engine.outputConnectionPoints(for: mixer, outputBus: 0)
            guard connections.count == 1, connections.first?.node === engine.outputNode,
                  let frames = AmbientFrameEchoCapture.renderTapFrames(mixer.outputFormat(forBus: 0)) else {
                return nil
            }
            mixer.installTap(onBus: 0, bufferSize: frames, format: nil, block: tap)
            return { mixer.removeTap(onBus: 0) }
        }
    }
}
#endif

extension AmbientEchoReferenceCapture {
    @MainActor
    final class FrameDelivery {
        private let options: AmbientFrameEchoCapture.Options
        private var owner: AmbientFrameEchoCapture?
        private var admission: AudioCaptureAdmission.EpochSnapshot?
        private var endingAdmission: AudioCaptureAdmission.EpochSnapshot?
        private var delivered: DeliveredBuffers?
        var hasInput = false

        init(_ options: AmbientFrameEchoCapture.Options) { self.options = options }

        func begin(admission: AudioCaptureAdmission, ending: AudioCaptureAdmission, delivered: DeliveredBuffers) {
            self.admission = admission.enableEpochSnapshot()
            endingAdmission = ending.enableEpochSnapshot()
            self.delivered = delivered
            owner = AmbientFrameEchoCapture(clock: options.clock, makeCanceller: options.makeCanceller,
                                            automaticTicks: options.automaticTicks, receive: options.receive)
        }

        func prepare(_ feed: AmbientEchoReferenceFeed) {
            feed.ingress.admission = admission
            feed.ingress.endingAdmission = endingAdmission
            feed.ingress.delivered = delivered
        }

        func publish(_ feed: AmbientEchoReferenceFeed, route: MacAmbientEchoRoute, engine: AVAudioEngine) {
            let qualification = route.takeSpeakerQualification()
            let timing = qualification.flatMap { options.timing(engine, $0) }
            let boundary = qualification == nil ? UInt64.max : feed.qualify(at: options.clock)
            hasInput = true
            owner?.bind(.init(feed: feed, captureEngine: ObjectIdentifier(engine), route: qualification,
                              qualifiedAt: boundary, timing: timing))
        }

        func end() {
            owner?.stop()
            owner = nil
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
        let feed: AmbientEchoReferenceFeed
        let microphone: AmbientEchoTapPort
        let render: AmbientEchoTapPort
        let remove: @MainActor () -> Void
        var route: MacAmbientEchoRoute?
    }

    private let engine: AVAudioEngine
    private let sink: Sink
    private let operations: Operations
    private let frameDelivery: FrameDelivery?
    private var installation: Installation?

    private init(engine: AVAudioEngine, sink: @escaping Sink, operations: Operations, frameDelivery: FrameDelivery?) {
        self.engine = engine
        self.sink = sink
        self.operations = operations
        self.frameDelivery = frameDelivery
    }

    isolated deinit {
        frameDelivery?.end()
        if installation != nil { stop() }
    }

    static func make(
        engine: AVAudioEngine, sink: @escaping Sink, operations: Operations,
        frames: AmbientFrameEchoCapture.Options? = nil
    ) -> AVAudioEngineCapture {
        let delivery = frames.map(FrameDelivery.init)
        let wrapper = Self(engine: engine, sink: sink, operations: operations, frameDelivery: delivery)
        var capture = operations.capture
        capture.start = { _ in try wrapper.start() }
        capture.stop = { _ in wrapper.stop() }
        let input = AVAudioEngineCapture(engine: engine, notificationCenter: .default, operations: capture)
        input.frameDelivery = delivery
        return input
    }

    private func start() throws {
        let feed = operations.makeFeed()
        frameDelivery?.prepare(feed)
        installation = try install(feed)
        try operations.capture.start(engine)
        let route = operations.qualify(engine)
        installation?.route = route
        if let frameDelivery {
            frameDelivery.publish(feed, route: route, engine: engine)
        } else if feed.bindLegacySink() {
            sink(feed, route)
        }
    }

    private func install(_ feed: AmbientEchoReferenceFeed) throws -> Installation {
        let microphone = try AmbientEchoTapPort(feed.ring(.microphone))
        do {
            let render = try AmbientEchoTapPort(feed.ring(.render))
            do {
                let remove = try operations.install(engine, (Self.callback(microphone), Self.callback(render)))
                return Installation(feed: feed, microphone: microphone, render: render, remove: remove)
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
        prior?.feed.retire()
        frameDelivery?.hasInput = false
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
            port.withStampedRing { ring, stamp in
                ring.submit(buffer, timing: AmbientEchoTapRing.Timing(time), stamp: stamp)
            }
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
