#if os(macOS)
import AVFAudio
import Dispatch
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

extension PathBTests.Framing {
    @Test func testMobileAndIPadOnMacKeepBaselineAmbientPath() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let station = try String(contentsOf: root.appendingPathComponent("Apps/Hail-iOS/StationCard.swift"),
                                 encoding: .utf8)
        #expect(station.contains("""
                        #if os(macOS) && !SWIFT_PACKAGE
                        let capture = echoGuard.macAmbientCapture(makeCanceller: HailApp.makeEchoCanceller)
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

        let baseline = try await wireBytes(PathBFixture(enabled: false))
        try #require(baseline.count == 4 && baseline[1][400..<2_600].allSatisfy { $0 == 0 })
        let clear = try await wireBytes(PathBFixture(enabled: false), reply: false)
        try #require(clear[1] != baseline[1] && clear[2] != baseline[2])
        let routes: [([AudioOutputKind], Bool)] = [
            ([.wiredHeadphones], false), ([.builtInSpeaker], false), ([.builtInSpeaker], true)
        ]
        for (ports, onMac) in routes {
            let mode = AmbientCaptureModeResolver.mode(for: ports, onMac: onMac)
            let mobile = PathBFixture()
            mobile.mobileMode = mode
            let bytes = try await wireBytes(mobile)
            #expect(bytes == (mode == .voiceProcessing ? clear : baseline) && !mobile.echoGuard.masksDuringReplies)
            #expect(mobile.factoryCalls == 0 && mobile.installs == 0)
            #expect(mobile.plainInstalls == (mode == .plain ? 1 : 0))
            #expect(mobile.voiceInstalls == (mode == .voiceProcessing ? 1 : 0))
        }
        let explicit = PathBFixture()
        explicit.mobileMode = .voiceProcessing
        explicit.echoGuard.masksDuringReplies = true
        #expect(try await wireBytes(explicit) == baseline)
    }

    private func wireBytes(_ fixture: PathBFixture, reply: Bool = true) async throws -> [Data] {
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        for turn in 1...4 {
            if reply && turn == 2 { fixture.beginReply() }
            if reply && turn == 3 { fixture.beginTail() }
            if reply && turn == 4 { fixture.endTail() }
            try fixture.mic(sample: { Int16(2_000 + $0 % 17) })
            try await fixture.waitForEncode(turn)
        }
        await streamer.stop()
        return await fixture.wire.payloads.map(\.bytes)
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
            let stalled = index == 3
            let elapsed = try await encodeSpan(fixture, frames: frames, turn: index + 2,
                                                probe: probe, stalled: stalled)
            #expect(elapsed >= .milliseconds(80))
            if stalled { #expect(elapsed <= .milliseconds(275)) }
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

    @Test func formatChangeFlushesSelectedPCMWithoutLeakingIntoTheNewFormat() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        streamer.opensAsResume = true
        try streamer.start()
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        for turn in 2...4 { try await fixture.feedAfterReady(turn, probe: probe) }
        try await PathBFixture.wait { await fixture.wire.payloads.count >= 2 }
        #expect(await fixture.wire.payloads[1].pathBSamples[800] > 7_000)

        let micTap = try #require(fixture.micTap)
        let firstNewSample = fixture.sentMic / 3
        let changed = try PathBFixture.buffer(1_600, rate: 16_000) { _ in 2_000 }
        for index in 0..<3 {
            try fixture.render(through: fixture.sentMic + (index + 1) * 4_800 + 960)
            micTap(changed, PathBFixture.stamp(firstNewSample + index * 1_600, rate: 16_000))
            try await fixture.waitForEncode(index + 5)
        }
        await streamer.stop()
        let packets = await fixture.wire.payloads
        try #require(packets.count == 7)
        #expect(packets.allSatisfy { $0.bytes.count == 3_200 && $0.streamID == streamer.streamID })
        #expect(packets.map(\.sequence) == Array(0..<7))
        #expect(packets.map(\.isResume) == [true, false, false, false, false, false, false])
        #expect(packets.map(\.isFinal) == [false, false, false, false, false, false, true])
        #expect(packets[3].pathBSamples[1_500] > 7_000)
        #expect(packets.suffix(3).allSatisfy { $0.bytes == Data(count: 3_200) })
    }

    private func encodeSpan(
        _ fixture: PathBFixture, frames: Int, turn: Int, probe: PathBProbe, stalled: Bool
    ) async throws -> Duration {
        probe.stalled = stalled
        try fixture.render(through: fixture.sentMic + frames + 960)
        let midpoint = Int64((fixture.sentMic - 4_800 + frames / 2) / 3)
        if !stalled { await fixture.wire.pause(on: turn) }
        try fixture.mic(frames)
        let start = ContinuousClock.now
        if stalled {
            try await fixture.waitForEncode(turn)
        } else {
            try await fixture.encodeAfterReady(turn) { probe.preparedThrough > midpoint }
        }
        let encodedAt = await fixture.wire.encodeTimes[turn - 1]
        return start.duration(to: encodedAt)
    }

    @Test func backlogOverflowRetiresTheReadyHeadBeforeEncoding() async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try fixture.mic()
        try await fixture.waitForEncode(1)
        try await fixture.feedAfterReady(2, probe: probe)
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

#endif
