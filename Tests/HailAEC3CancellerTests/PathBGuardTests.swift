#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailCore

extension PathBTests.AmbientWiringPathBGuard {
    enum Loss: CaseIterable { case render, worker, device, route }

    @Test(arguments: Loss.allCases)
    func testMacAEC3QualificationLossMasksThroughReplyTail(_ loss: Loss) async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        #expect(fixture.timingCalls == 0 && fixture.qualifications == 0)
        try streamer.start()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)
        try await fixture.feedAfterReady(2, probe: probe)
        try await fixture.feedAfterReady(3, probe: probe)
        try await fixture.feedAfterReady(4, probe: probe)
        try await PathBFixture.wait { await fixture.wire.payloads.count >= 2 }
        #expect(await fixture.wire.payloads[1].pathBSamples[800] > 7_000)
        switch loss {
        case .render: break
        case .worker: probe.fail = true
        case .device: fixture.bindingCurrent = false
        case .route: fixture.routeChanged?()
        }
        try await input(fixture, turn: 5, render: loss != .render)
        try await PathBFixture.wait { probe.resets > 0 }
        probe.fail = false
        fixture.bindingCurrent = true
        try await input(fixture, turn: 6)
        fixture.beginTail()
        try await input(fixture, turn: 7)
        fixture.endTail()
        try await input(fixture, turn: 8)
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 9)
        try await fixture.feedAfterReady(10, probe: probe)
        await streamer.stop()
        let samples = await fixture.wire.payloads.flatMap { $0.pathBSamples }
        #expect([4, 5, 6].allSatisfy { nearZero(samples, packet: $0) })
        #expect(samples[7 * 1_600 + 800] == 2_000)
        #expect(samples[9 * 1_600 + 800] > 7_000)
        #expect(probe.resets >= 1 && fixture.factoryCalls == 2)
    }

    enum Fallback: CaseIterable {
        case headphones, unknown, absent, wrongProof, wrongEngine, detached, noCallbacks, unavailable, setupError
    }

    @Test(arguments: Fallback.allCases)
    func unqualifiedOrNonDeliveringSetupKeepsOrdinaryMaskedCapture(_ fallback: Fallback) async throws {
        let fixture = PathBFixture()
        configure(fixture, for: fallback)
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        let deliver = fallback != .noCallbacks
        try await input(fixture, turn: 1, render: deliver)
        try await input(fixture, turn: 2, render: deliver)
        fixture.beginTail()
        try await input(fixture, turn: 3, render: deliver)
        fixture.endTail()
        try await input(fixture, turn: 4, render: deliver)
        await streamer.stop()
        let samples = await fixture.wire.payloads.flatMap { $0.pathBSamples }
        #expect([0, 1, 2].allSatisfy { nearZero(samples, packet: $0) })
        #expect(samples[3 * 1_600 + 800] == 2_000)
        #expect(fixture.factoryCalls == 0)
        if fallback == .wrongEngine || fallback == .detached {
            #expect(fixture.timingCalls == 0 && fixture.qualifications == 0 && fixture.installs == 0)
        }
        if fallback == .noCallbacks { #expect(fixture.installs == 1 && fixture.removals == 1) }
    }

    private func configure(_ fixture: PathBFixture, for fallback: Fallback) {
        switch fallback {
        case .headphones: fixture.route = .verifiedPrivateHeadphones
        case .unknown: fixture.route = .unknown
        case .absent: fixture.proof = .absent
        case .wrongProof: fixture.proof = .wrongEngine
        case .wrongEngine: fixture.player.wrongEngine = true
        case .detached: fixture.player.attaches = false
        case .noCallbacks: break
        case .unavailable: fixture.setup = .unavailable
        case .setupError: fixture.setup = .throwsError
        }
    }
}

extension PathBTests.AmbientWiringPathBGuard {
    @Test func testMacAEC3OffMatchesMainAndOnWaitsForNextReply() async throws {
        let probe = PathBProbe()
        let primary = PathBFixture { probe }
        let streamer = try #require(primary.streamer)
        try streamer.start()
        primary.beginReply()
        try await primary.warmUpReply(encoding: 1)
        try await primary.feedAfterReady(2, probe: probe)
        await primary.wire.pause(on: 3)
        try primary.render(through: primary.sentMic + 5_760)
        try primary.mic()
        try await PathBFixture.wait { await primary.wire.entered == 3 && probe.preparedThrough > 2_400 }
        #expect(probe.submissions > 10)
        primary.preference.setEnabled(false)
        await primary.wire.release()
        try await primary.waitForEncode(3)
        primary.preference.setEnabled(true)
        try await input(primary, turn: 4)
        primary.beginTail()
        try await input(primary, turn: 5)
        primary.endTail()
        primary.beginReply()
        try await primary.warmUpReply(encoding: 6)
        try await primary.feedAfterReady(7, probe: probe)
        await streamer.stop()
        let replaced = await primary.wire.payloads.flatMap { $0.pathBSamples }
        #expect(replaced[1 * 1_600 + 800] > 7_000)
        #expect([2, 3, 4].allSatisfy { nearZero(replaced, packet: $0) })
        #expect(replaced[6 * 1_600 + 800] > 7_000)
        let main = try await baselineBytes(native: false)
        let off = try await baselineBytes(native: true)
        #expect(off == main)
    }

    enum HardMask: CaseIterable { case tapToTalk, explicitSetting }
    @Test(arguments: HardMask.allCases)
    func testMacAEC3PreservesHardMasksAndAdmission(_ mask: HardMask) async throws {
        let probe = PathBProbe()
        let fixture = PathBFixture { probe }
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        fixture.beginReply()
        try await fixture.warmUpReply(encoding: 1)
        try await fixture.feedAfterReady(2, probe: probe)
        await fixture.wire.pause(on: 3)
        try fixture.render(through: fixture.sentMic + 5_760)
        try fixture.mic()
        try await PathBFixture.wait { await fixture.wire.entered == 3 && probe.preparedThrough > 2_400 }
        switch mask {
        case .tapToTalk: fixture.echoGuard.setTapCaptureActive(true)
        case .explicitSetting: fixture.echoGuard.masksDuringReplies = true
        }
        await fixture.wire.release()
        try await fixture.waitForEncode(3)
        if mask == .tapToTalk { fixture.echoGuard.setTapCaptureActive(false) }
        try await input(fixture, turn: 4)
        fixture.echoGuard.masksDuringReplies = false
        try await input(fixture, turn: 5)
        try await input(fixture, turn: 6)
        try await PathBFixture.wait { await fixture.wire.payloads.count >= 4 }
        await fixture.wire.pause(on: 7)
        try fixture.mic()
        try await PathBFixture.wait { await fixture.wire.entered == 7 }
        streamer.suspendTransport()
        await fixture.wire.release()
        await streamer.stop()
        let samples = await fixture.wire.payloads.flatMap { $0.pathBSamples }
        #expect(samples[1 * 1_600 + 800] > 7_000)
        #expect([2, 3].allSatisfy { nearZero(samples, packet: $0) })
        #expect(await fixture.wire.encodeCount == 6)
        #expect(probe.resets > 0)
    }

    private func baselineBytes(native: Bool) async throws -> [Data] {
        let fixture = PathBFixture(enabled: false, baseline: !native)
        let streamer = try #require(fixture.streamer)
        try streamer.start()
        try await input(fixture, turn: 1)
        fixture.beginReply()
        try await input(fixture, turn: 2)
        fixture.beginTail()
        try await input(fixture, turn: 3)
        fixture.endTail()
        try await input(fixture, turn: 4)
        await streamer.stop()
        #expect(fixture.installs == 0 && fixture.factoryCalls == 0)
        return await fixture.wire.payloads.map(\.bytes)
    }

    func input(_ fixture: PathBFixture, turn: Int, render: Bool = true) async throws {
        if render { try fixture.render(through: fixture.sentMic + 5_760) }
        try fixture.mic()
        try await fixture.waitForEncode(turn)
    }

    func nearZero(_ samples: [Int16], packet: Int) -> Bool {
        let start = packet * 1_600 + 200
        let end = start + 1_100
        return end <= samples.count && samples[start..<end].allSatisfy { abs(Int($0)) <= 1 }
    }
}
#endif
