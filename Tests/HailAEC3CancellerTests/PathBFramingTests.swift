#if os(macOS)
import AVFAudio
import Dispatch
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

@Suite(.serialized)
@MainActor
struct PathBFramingTests {
    @Test func testMobileAndIPadOnMacKeepBaselineAmbientPath() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let station = try String(contentsOf: root.appendingPathComponent("Apps/Hail-iOS/StationCard.swift"),
                                 encoding: .utf8)
        #expect(station.contains("""
                        #if os(macOS) && !SWIFT_PACKAGE
                        let capture = echoGuard.macAmbientCapture(registry: HailApp.echoCancellers)
                        #else
                        // Headphones keep their A2DP route only without voice processing (#343).
                        let capture = try echoGuard.ambientCapture(mode: StationPlatform.ambientCaptureMode)
                        #endif
        """))
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let phone = try #require(project.range(of: "  Hail-iOS:\n"))
        let mac = try #require(project.range(of: "  Hail-macOS:\n"))
        #expect(!project[phone.lowerBound..<mac.lowerBound].contains("HailAEC3Canceller"))
        #expect(AmbientCaptureModeResolver.mode(for: [.builtInSpeaker]) == .voiceProcessing)
        #expect(AmbientCaptureModeResolver.mode(for: [.wiredHeadphones]) == .plain)
        #expect(AmbientCaptureModeResolver.mode(for: [.builtInSpeaker], onMac: true) == .plain)
    }

    @Test func testMacAEC3SplicesBeforeEncodingWithoutChangingCadence() async throws {
        let probe = PathBProbe()
        probe.value = { $0 < 1_600 ? 9_000 : -9_000 }
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        streamer.opensAsResume = true
        try streamer.start()
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        for (index, frames) in [1_993, 2_807, 4_800, 4_800, 4_800].enumerated() {
            probe.stalled = index == 3
            try fixture.render(through: fixture.sentMic + frames + 960)
            let start = ContinuousClock.now
            try fixture.mic(frames)
            try await fixture.waitForEncode(index + 2)
            #expect(start.duration(to: .now) >= .milliseconds(85))
        }
        await streamer.stop()
        let packets = await fixture.wire.payloads
        #expect(packets.map(\.sequence) == Array(0..<5))
        #expect(packets.allSatisfy { $0.bytes.count == 3_200 && $0.streamID == streamer.streamID })
        #expect(packets.map(\.isResume) == [true, false, false, false, false])
        #expect(packets.map(\.isFinal) == [false, false, false, false, true])
        let samples = packets.flatMap(\.pathBSamples)
        #expect(samples[2_400] > 7_000)
        #expect(samples[4_000] < -7_000)
        #expect(abs(Int(samples[5_600])) <= 1)
        #expect(samples[7_200] < -7_000)
    }

    @Test func backlogOverflowRetiresTheReadyHeadBeforeEncoding() async throws {
        let fixture = PathBFixture()
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        try fixture.render(through: 10_560)
        try fixture.mic()
        try await fixture.waitForEncode(2)
        await fixture.wire.pause(on: 3)
        for _ in 0..<16 {
            try fixture.render(through: fixture.sentMic + 5_760)
            try fixture.mic()
            try await Task.sleep(for: .milliseconds(4))
        }
        try await PathBFixture.wait { await streamer.droppedCaptureBufferCount > 0 }
        try await PathBFixture.wait { await fixture.wire.entered >= 3 }
        await fixture.wire.release()
        try await fixture.waitForEncode(5)
        await streamer.stop()
        let packets = await fixture.wire.payloads
        try #require(packets.count >= 4)
        #expect(packets[1].pathBSamples[800] > 7_000)
        #expect(packets.dropFirst(2).allSatisfy { abs(Int($0.pathBSamples[800])) <= 1 })
    }

    @Test func nativeTimingRejectsUnmatchedOrOverBudgetAnchors() {
        let clock = AmbientFrameEchoCapture.Clock(ticks: { 0 }, nanoseconds: { $0 })
        let mix = AmbientEchoTapRing.Timing(AVAudioTime(hostTime: 900_000, sampleTime: 64, atRate: 48_000))
        let out = AmbientEchoTapRing.Timing(AVAudioTime(hostTime: 1_000_000, sampleTime: 64, atRate: 48_000))
        let next = AmbientEchoTapRing.Timing(AVAudioTime(hostTime: 2_000_000, sampleTime: 128, atRate: 48_000))
        let slow = AmbientEchoTapRing.Timing(AVAudioTime(hostTime: 1_000_000, sampleTime: 64, atRate: 1_000))
        let valid = MacAmbientEchoOutputUnit.measure(mixer: mix, output: out, confirmedOutput: out,
                                                     hardwareLatency: 0.001, clock: clock)
        #expect(valid?.delay == 1_100_000 && valid?.error == 20_857)
        #expect(MacAmbientEchoOutputUnit.measure(mixer: mix, output: out, confirmedOutput: next,
                                                hardwareLatency: 0.001, clock: clock) == nil)
        #expect(MacAmbientEchoOutputUnit.measure(mixer: slow, output: slow, confirmedOutput: slow,
                                                hardwareLatency: 0.001, clock: clock) == nil)
    }
}

extension PathBFramingTests {
    @Test func ordinaryTapReturnsWhileOptionalAllocatorIsBlocked() async throws {
        let fixture = PathBFixture()
        let tap = Mutex<AudioEngineOperations.Tap?>(nil)
        fixture.onMicInstall = { callback in tap.withLock { $0 = callback } }
        let allocated = DispatchSemaphore(value: 0)
        let callbackReturned = DispatchSemaphore(value: 0)
        let native = AmbientEchoTapRing.Storage.live
        fixture.storage = .init(allocate: { bytes in
            allocated.signal()
            #expect(callbackReturned.wait(timeout: .now() + .seconds(2)) == .success)
            return native.allocate(bytes)
        }, release: native.release)
        Thread.detachNewThread {
            guard allocated.wait(timeout: .now() + .seconds(2)) == .success else { return }
            defer { callbackReturned.signal() }
            guard let callback = tap.withLock({ $0 }),
                  let buffer = try? PathBFixture.buffer(4_800, sample: { _ in 2_000 }) else { return }
            callback(buffer, PathBFixture.stamp(0))
        }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        try await fixture.waitForEncode(1)
        await streamer.stop()
        #expect(await fixture.wire.payloads.first?.pathBSamples[800] == 2_000)
    }

    @Test func testMacAEC3AddsNoTapAllocationsOrLocks() async throws {
        let fixture = PathBFixture()
        let allocatorCalls = Atomic(0)
        let drainEntered = DispatchSemaphore(value: 0)
        let tapReturned = DispatchSemaphore(value: 0)
        let blocked = Atomic(false)
        let returnedBeforeDrain = Atomic(false)
        let native = AmbientEchoTapRing.Storage.live
        var storage = AmbientEchoTapRing.Storage(allocate: { bytes in
            allocatorCalls.wrappingAdd(1, ordering: .relaxed)
            return native.allocate(bytes)
        }, release: native.release)
        storage.duringDrainCopy = {
            guard blocked.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { return }
            drainEntered.signal()
            let returned = tapReturned.wait(timeout: .now() + .seconds(2)) == .success
            returnedBeforeDrain.store(returned, ordering: .relaxed)
        }
        fixture.storage = storage
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        let mic = try #require(fixture.micTap)
        let render = try #require(fixture.renderTap)
        Thread.detachNewThread {
            guard drainEntered.wait(timeout: .now() + .seconds(2)) == .success else { return }
            defer { tapReturned.signal() }
            guard let buffer = try? PathBFixture.buffer(4_800, sample: { _ in 2_000 }) else { return }
            render(buffer, PathBFixture.stamp(10_560))
            mic(buffer, PathBFixture.stamp(9_600))
        }
        try fixture.render(through: 10_560)
        try fixture.mic()
        try await fixture.waitForEncode(3)
        await streamer.stop()
        let callbackWasIndependent = blocked.load(ordering: .relaxed) && returnedBeforeDrain.load(ordering: .relaxed)
        #expect(callbackWasIndependent)
        #expect(allocatorCalls.load(ordering: .relaxed) == 1)
    }
}
#endif
