// swiftlint:disable file_length
import AVFAudio
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import HailCore

@MainActor
@Suite struct AmbientFrameEchoCaptureTests {
    @Test func unequalCallbacksPreserveSignedPositionsPhaseAndBothNativeFormats() throws {
        let fixture = try FrameFixture(micRate: 44_100, renderRate: 48_000)
        try fixture.seed()
        try fixture.push(.microphone, at: 8_192, frames: 4_096)
        try fixture.push(.render, at: 7_168, frames: 4_096)
        fixture.advance(to: 25)
        for tick in UInt64(26)...36 { fixture.advance(to: tick) }

        let frames = fixture.probe.pending.map { $0.release().frame }
        #expect(frames.count == 12)
        #expect(frames.map(\.startSample) == (0..<12).map { Int64($0 * 160) })
        for index in 1..<frames.count {
            let first = (index - 1) * 160
            let expected = (first..<(first + 160)).map(FrameFixture.expectedRamp)
            #expect(frames[index].samples == expected)
        }
        #expect(fixture.probe.references.count == 11)
        #expect(fixture.probe.references.allSatisfy { $0.samples.allSatisfy { $0 == 12_288 } })
        #expect(!fixture.probe.calledOnMain)
    }

    @Test func confirmedRenderSilencePairsButMissingCoverageOrTimingProofDoesNot() throws {
        let silent = try FrameFixture()
        try silent.seed(render: .silence)
        silent.advance(to: 26)
        let confirmed = try #require(silent.probe.pending.last)
        #expect(confirmed.delivery.allowsPCM)
        #expect(silent.probe.references.first?.samples == Array(repeating: 0, count: 160))

        let absent = try FrameFixture()
        try absent.seed(render: nil)
        absent.advance(to: 26)
        #expect(absent.probe.references.isEmpty)
        let missing = try #require(absent.probe.pending.last)
        #expect(missing.release().frame.samples == Array(repeating: 0, count: 160))

        let unknown = try FrameFixture(knownTiming: false)
        try unknown.seed()
        unknown.advance(to: 26)
        #expect(unknown.probe.references.isEmpty)
        #expect(unknown.probe.pending.last?.delivery.allowsPCM == false)
    }

    @Test func routeScopedSignedOffsetChangesWhichRenderSamplesCoverCapture() throws {
        let shifted = try FrameFixture(offset: 5_062_500) // The first capture sample precedes render by one sample.
        try shifted.seed()
        shifted.advance(to: 26)
        #expect(shifted.probe.captures.isEmpty)

        let earlier = try FrameFixture(offset: -2_000_000)
        try earlier.seed()
        earlier.advance(to: 26)
        #expect(earlier.probe.captures.count == 1)
    }

    @Test(arguments: FrameFault.allCases, [AmbientEchoReferenceFeed.Source.microphone, .render])
    func carry2DiscontinuitiesOnEitherTapInvalidateAHandedOverPair(
        fault: FrameFault, source: AmbientEchoReferenceFeed.Source
    ) throws {
        let fixture = try FrameFixture()
        let pair = try fixture.ready()
        try fixture.inject(fault, source)
        #expect(!pair.delivery.allowsPCM) // Uninspected publication or ingress fault.
        #expect(pair.release().frame.samples.allSatisfy { $0 == 0 })
        fixture.advance(to: 27)
        #expect(!pair.delivery.allowsPCM) // Inspected break retires the continuity epoch.
        #expect(fixture.probe.pending.last?.release().frame.samples.allSatisfy { $0 == 0 } == true)
        fixture.advance(to: 28)
        #expect(!pair.delivery.allowsPCM) // A subsequent clean drain cannot revalidate the retired epoch.
    }

    @Test func carry1GenerationAdmissionAndRouteAreRecheckedAtUseAndRelease() throws {
        for edge in [FrameProbe.Edge.render, .process] {
            let fixture = try FrameFixture()
            try fixture.seed()
            let admission = fixture.admission
            fixture.probe.intercept(edge) { admission.setPaused(true) }
            fixture.advance(to: 26)
            #expect(fixture.probe.references.count == 1)
            #expect(fixture.probe.captures.count == (edge == .render ? 0 : 1))
            #expect(fixture.probe.pending.last?.delivery.allowsPCM == false)
        }

        let fixture = try FrameFixture()
        let pair = try fixture.ready()
        fixture.admission.setPaused(true)
        fixture.admission.setPaused(false)
        #expect(pair.release().frame.samples.allSatisfy { $0 == 0 })
    }

    @Test func carry3IngressOverflowAdmissionCloseAndRetirementImmediatelyRevokeHandedOverPair() throws {
        let overflow = try FrameFixture()
        let pair = try overflow.ready()
        try overflow.overflow()
        #expect(!pair.delivery.allowsPCM)
        overflow.advance(to: 27)
        #expect(!pair.delivery.allowsPCM)

        let admission = try FrameFixture()
        let paused = try admission.ready()
        admission.admission.setPaused(true)
        #expect(!paused.delivery.allowsPCM)

        let retirement = try FrameFixture()
        let retired = try retirement.ready()
        retirement.feed.retire()
        #expect(!retired.delivery.allowsPCM)
    }

    @Test func carry4AdmissionCloseAndRouteRetirementNeverWaitOnABlockedOwnerCallout() throws {
        let fixture = try FrameFixture()
        let pair = try fixture.ready()
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        fixture.probe.intercept(.receive) {
            entered.signal()
            #expect(resume.wait(timeout: .now() + .seconds(5)) == .success)
        }
        fixture.clock.set(tick: 27)
        let owner = fixture.owner
        DispatchQueue.global().async { owner.tickForTesting(); returned.signal() }
        defer { resume.signal() }
        try #require(entered.wait(timeout: .now() + .seconds(3)) == .success)
        fixture.admission.setPaused(true)
        fixture.feed.retire()
        fixture.route.stopObserving()
        owner.stop()
        #expect(pair.release().frame.samples.allSatisfy { $0 == 0 })
        #expect(returned.wait(timeout: .now()) == .timedOut)
        resume.signal()
        try #require(returned.wait(timeout: .now() + .seconds(3)) == .success)
    }

    @Test func lateTicksExpireMissedSlotsAsTimedSilenceAndNeverBurst() throws {
        let fixture = try FrameFixture(latency: 80)
        _ = try fixture.ready()
        let count = fixture.probe.pending.count
        fixture.advance(to: 31)
        fixture.advance(to: 31)
        #expect(fixture.probe.pending.count == count + 1)
        let pending = try #require(fixture.probe.pending.last)
        #expect(pending.delivery.startSample == 6 * 160 - 80)
        #expect(pending.delivery.missedSlots == 3)
        #expect(pending.delivery.outputLatencySamples == 80 && pending.delivery.stagingNanoseconds == 250_000_000)
        #expect(pending.release().frame.samples.allSatisfy { $0 == 0 })
    }

    @Test func stagingQueueOverflowIsABreakEvenWithoutNativeRingOverflow() throws {
        let fixture = try FrameFixture()
        let pair = try fixture.ready()
        for offset in 2...10 { try fixture.push(.microphone, at: offset * 4_096, frames: 4_096) }
        #expect(fixture.feed.publication(.microphone).faults == 0)
        fixture.advance(to: 27)
        #expect(!pair.delivery.allowsPCM)
        #expect(fixture.probe.captures.count == 1)
    }
}

extension AmbientFrameEchoCaptureTests {
    @Test func warmupAndLateCompletionsStaySilentAcrossRepeatedNativePositions() throws {
        let fixture = try FrameFixture(latency: 160, warmup: 2)
        try fixture.seed()
        fixture.advance(to: 26)
        let warming = try #require(fixture.probe.pending.last?.release())
        #expect(warming.diagnostics.state == .adapting)
        #expect(warming.frame.samples.allSatisfy { $0 == 0 })
        fixture.advance(to: 27)
        fixture.advance(to: 28)
        let previous = try #require(fixture.probe.pending.last)
        #expect(previous.delivery.allowsPCM)

        // Rebind at the same signed native sample positions and with the same native formats.
        fixture.feed.retire()
        let replacement = try FrameFixture(latency: 160, startTick: 3)
        try replacement.seed()
        fixture.owner.bind(replacement.binding)
        fixture.advance(to: 29)
        #expect(!previous.delivery.allowsPCM)
        #expect(fixture.probe.pending.last?.release().diagnostics.state == .adapting)
        fixture.advance(to: 30)
        fixture.advance(to: 31)
        #expect(fixture.probe.pending.last?.delivery.allowsPCM == true)
        #expect(fixture.probe.pending.map(\.delivery.startSample).elementsEqual(
            fixture.probe.pending.map(\.delivery.startSample).sorted()
        ))
    }

    @Test func outputWhichReturnsAfterTheSlotExpiresCannotBeReleased() throws {
        let fixture = try FrameFixture()
        try fixture.seed()
        let clock = fixture.clock
        fixture.probe.intercept(.process) { clock.set(tick: 27) }
        fixture.advance(to: 26)
        #expect(fixture.probe.captures.count == 1)
        #expect(fixture.probe.pending.last?.release().frame.samples.allSatisfy { $0 == 0 } == true)
    }

    @Test func uninspectedContinuousPublicationBlocksReleaseUntilValidated() throws {
        let fixture = try FrameFixture()
        let pair = try fixture.ready()
        try fixture.push(.microphone, at: 8_192, frames: 4_096)
        #expect(!pair.delivery.allowsPCM)
        fixture.advance(to: 27)
        #expect(pair.delivery.allowsPCM)
    }
}

enum FrameFault: CaseIterable, Sendable {
    case forwardGap, overlap, reset, missingHost, missingSample, clockForward, clockBackward
    case formatChange, unsupportedFormat, unsupportedBuffer, rejectedClaim
}

@MainActor
final class FrameFixture {
    enum Signal { case ramp, constant, silence }

    let feed = AmbientEchoReferenceFeed()
    let admission = AudioCaptureAdmission()
    let route: MacAmbientEchoRoute
    let clock = VirtualFrameClock()
    let probe = FrameProbe()
    let owner: AmbientFrameEchoCapture
    let binding: AmbientFrameEchoCapture.Binding
    let mic: AmbientEchoTapPort
    let render: AmbientEchoTapPort
    private let micRate: Int
    private let renderRate: Int
    private let startTick: UInt64

    init(micRate: Int = 48_000, renderRate: Int = 44_100, knownTiming: Bool = true, offset: Int64 = 0,
         latency: Int64 = 0, warmup: Int = 0, startTick: UInt64 = 0, route: MacAmbientEchoRoute? = nil) throws {
        self.micRate = micRate
        self.renderRate = renderRate
        self.startTick = startTick
        self.route = route ?? MacAmbientEchoRoute(observers: [], qualify: { .roomSpeaker })
        clock.set(tick: startTick)
        feed.ingress.admission = admission.enableEpochSnapshot()
        mic = try AmbientEchoTapPort(feed.ring(.microphone))
        render = try AmbientEchoTapPort(feed.ring(.render))
        let token = try #require(self.route.takeSpeakerQualification())
        let timing = AmbientFrameEchoCapture.TimingProof(
            route: token, replyEngine: ObjectIdentifier(feed), mixerToPlayoutNanoseconds: offset,
            uncertaintyNanoseconds: 0
        )
        binding = .init(feed: feed, captureEngine: ObjectIdentifier(feed), route: token,
                        qualifiedAt: feed.qualify(at: clock.input),
                        timing: knownTiming ? timing : nil)
        let probe = probe
        owner = AmbientFrameEchoCapture(clock: clock.input, makeCanceller: {
            FrameProbe.Canceller(probe, latency: latency, warmup: warmup)
        }, automaticTicks: false, receive: probe.receive)
        owner.bind(binding)
        owner.tickForTesting()
    }

    isolated deinit {
        feed.retire()
        mic.close()
        render.close()
        owner.stop()
        mic.retire()
        render.retire()
    }

    func advance(to tick: UInt64) {
        clock.set(tick: tick)
        owner.tickForTesting()
    }

    func seed(render: Signal? = .constant) throws {
        try push(.microphone, at: 0, frames: 4_096)
        try push(.microphone, at: 4_096, frames: 4_096)
        if let render {
            try push(.render, at: 0, frames: 4_096, signal: render)
            try push(.render, at: 4_096, frames: 3_072, signal: render)
        }
    }

    func ready() throws -> AmbientFrameEchoCapture.Pending {
        try seed()
        advance(to: 25)
        advance(to: 26)
        if probe.latency != 0 { advance(to: 27) }
        let result = try #require(probe.pending.last)
        if probe.latency == 0 { try #require(result.delivery.allowsPCM) }
        return result
    }

    func overflow() throws {
        for index in 0...AmbientEchoTapRing.capacity {
            try push(.microphone, at: 8_192 + 3 * index, frames: 3)
        }
    }

    func inject(_ fault: FrameFault, _ source: AmbientEchoReferenceFeed.Source) throws {
        let next = source == .microphone ? 8_192 : 7_168
        switch fault {
        case .forwardGap: try push(source, at: next, frames: 480, sampleShift: 1)
        case .overlap: try push(source, at: next, frames: 480, sampleShift: -1)
        case .reset: try push(source, at: next, frames: 480, sampleShift: -next)
        case .missingHost, .missingSample: try push(source, at: next, frames: 480, absent: fault)
        case .clockForward: try push(source, at: next, frames: 480, hostShift: 40_000_000)
        case .clockBackward: try push(source, at: next, frames: 480, hostShift: -120_000_000)
        case .formatChange: try push(source, at: next, frames: 480, channels: 1)
        case .unsupportedFormat: try push(source, at: next, frames: 480, formatRate: 32_000)
        case .unsupportedBuffer: try push(source, at: next, frames: AmbientEchoTapRing.maximumFrames + 1)
        case .rejectedClaim:
            let port = source == .microphone ? mic : render
            port.withRing { _ in port.withRing { _ in Issue.record("Overlapping callback took the ring") } }
        }
    }

    func push(
        _ source: AmbientEchoReferenceFeed.Source, at index: Int, frames: Int, signal: Signal? = nil,
        sampleShift: Int = 0, hostShift: Int64 = 0, absent: FrameFault? = nil, channels: UInt32 = 2,
        formatRate: Int? = nil
    ) throws {
        let isMic = source == .microphone
        let rate = isMic ? micRate : renderRate
        let offset = isMic ? 5_000_000 : 0
        let elapsed = Int64((Double(index) * 1_000_000_000 / Double(rate)).rounded())
        let host = ClockOrigin.at(startTick) + UInt64(elapsed + Int64(offset) + hostShift)
        let position = Int64(index - 5_000 + sampleShift)
        let formatRate = Double(formatRate ?? rate)
        let time = Self.timestamp(host: host, position: position, rate: formatRate, absent: absent)
        let buffer = try Self.buffer(frames, index: index, rate: formatRate, channels: channels,
                                     signal: signal ?? (isMic ? .ramp : .constant))
        let port = isMic ? mic : render
        port.withStampedRing { ring, stamp in ring.submit(buffer, timing: .init(time), stamp: stamp) }
    }

    private static func timestamp(host: UInt64, position: Int64, rate: Double, absent: FrameFault?) -> AVAudioTime {
        switch absent {
        case .missingHost: AVAudioTime(sampleTime: position, atRate: rate)
        case .missingSample: AVAudioTime(hostTime: host)
        default: AVAudioTime(hostTime: host, sampleTime: position, atRate: rate)
        }
    }

    static func expectedRamp(_ offset: Int) -> Int16 {
        let native = Double(offset) * 44_100 / 16_000
        let base = Int(native)
        let fraction = native - Double(base)
        return Int16((Double(base % 256) * (1 - fraction) + Double((base + 1) % 256) * fraction + 200).rounded())
    }

    private static func buffer(
        _ frames: Int, index: Int, rate: Double, channels: UInt32, signal: Signal
    ) throws -> AVAudioPCMBuffer {
        let integer = signal == .ramp
        let format = try #require(AVAudioFormat(commonFormat: integer ? .pcmFormatInt16 : .pcmFormatFloat32,
                                                 sampleRate: rate, channels: channels, interleaved: integer))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)))
        buffer.frameLength = UInt32(frames)
        if integer {
            let data = try #require(buffer.int16ChannelData)
            for frame in 0..<frames {
                for channel in 0..<Int(channels) {
                    data[0][frame * Int(channels) + channel] = Int16(100 + (index + frame) % 256 + channel * 200)
                }
            }
        } else {
            let data = try #require(buffer.floatChannelData)
            for channel in 0..<Int(channels) {
                for frame in 0..<frames { data[channel][frame] = signal == .silence ? 0 : Float(channel + 1) / 4 }
            }
        }
        return buffer
    }
}

enum ClockOrigin {
    static func at(_ tick: UInt64) -> UInt64 { 1_000_000_000 + tick * 10_000_000 }
}

final class VirtualFrameClock: Sendable {
    private let now = Atomic(ClockOrigin.at(0))
    func set(tick: UInt64) { now.store(ClockOrigin.at(tick), ordering: .sequentiallyConsistent) }
    var input: AmbientFrameEchoCapture.Clock {
        .init(ticks: { self.now.load(ordering: .sequentiallyConsistent) }, nanoseconds: { $0 })
    }
}

final class FrameProbe: Sendable {
    enum Edge: Equatable { case render, process, receive }

    private struct State {
        var references: [EchoPCMFrame] = []
        var captures: [EchoPCMFrame] = []
        var pending: [AmbientFrameEchoCapture.Pending] = []
        var latency: Int64 = 0
        var calledOnMain = false
        var edge: Edge?
        var action: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    var references: [EchoPCMFrame] { state.withLock { $0.references } }
    var captures: [EchoPCMFrame] { state.withLock { $0.captures } }
    var pending: [AmbientFrameEchoCapture.Pending] { state.withLock { $0.pending } }
    var latency: Int64 { state.withLock { $0.latency } }
    var calledOnMain: Bool { state.withLock { $0.calledOnMain } }

    func receive(_ pending: AmbientFrameEchoCapture.Pending) {
        state.withLock { $0.pending.append(pending) }
        observe(.receive)
    }

    func intercept(_ edge: Edge, perform action: @escaping @Sendable () -> Void) {
        state.withLock { $0.edge = edge; $0.action = action }
    }

    private func observe(_ edge: Edge) {
        let action = state.withLock { state in
            state.calledOnMain = state.calledOnMain || Thread.isMainThread
            guard state.edge == edge else { return nil as (@Sendable () -> Void)? }
            defer { state.action = nil; state.edge = nil }
            return state.action
        }
        action?()
    }

    final class Canceller: FrameEchoCanceller {
        let probe: FrameProbe
        let outputLatencySamples: Int64
        let warmup: Int
        var submissions = 0
        var diagnostics: EchoDiagnostics { EchoDiagnostics(state: submissions <= warmup ? .adapting : .ready) }

        init(_ probe: FrameProbe, latency: Int64, warmup: Int) {
            self.probe = probe
            outputLatencySamples = latency
            self.warmup = warmup
            probe.state.withLock { $0.latency = latency; $0.calledOnMain = Thread.isMainThread }
        }

        func reset() { submissions = 0 }
        func configure(format: EchoPCMFormat) throws(EchoCancellerError) {
            #expect(format == EchoPCMFormat(sampleRate: 16_000, channels: 1))
        }

        func render(reference: EchoPCMFrame) throws(EchoCancellerError) {
            probe.state.withLock { $0.references.append(reference) }
            probe.observe(.render)
        }

        func process(capture: EchoPCMFrame) throws(EchoCancellerError) -> (frame: EchoPCMFrame,
                                                                             diagnostics: EchoDiagnostics) {
            submissions += 1
            probe.state.withLock { $0.captures.append(capture) }
            probe.observe(.process)
            return (EchoPCMFrame(format: capture.format, startSample: capture.startSample - outputLatencySamples,
                                 samples: capture.samples), diagnostics)
        }
    }
}
