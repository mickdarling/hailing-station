import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
struct RetiredPrivacyPauseTests {
    @Test func replacementSocketCanSettleTheRetiredOwnersPause() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        let rig = device.rig, output = PausedReplyRig()
        let playback = output.controller
        rig.store.wireReplyPlayback(playback)
        try await device.connect()
        let host = rig.endpoint.id
        await device.owner.turnOn(for: try device.binding)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: host))
        playback.togglePause()
        try await rig.store.setPrivacy(on: true, host: host)
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !device.owner.isOn }
        try await rig.drop()
        try await rig.reconnect(mode: .duckMode(on: true))
        #expect(playback.privateEndpoints.contains(host))
        #expect(output.player.pending.isEmpty && !device.owner.isOn)
        try await rig.store.setPrivacy(on: false, host: host)
        try await device.confirmPrivacy(false)
        #expect(!playback.isPaused && output.player.resumeCount == 0)
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 2, endpoint: host))
        try await output.player.playNext()
        #expect(output.player.played.map(\.bytes.first) == [2])
        await device.close()
    }

    @Test func laterPauseAndMuteSurviveTheRetiredOwnersStopAndExit() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        let rig = device.rig, output = PausedReplyRig()
        let playback = output.controller
        rig.store.wireReplyPlayback(playback)
        try await device.connect()
        let host = rig.endpoint.id
        playback.ingest(idleAudio(idleReply(), sequence: 0, final: true, byte: 1, endpoint: host))
        playback.togglePause()
        try await device.confirmPrivacy(true)
        playback.togglePause()
        playback.togglePause()
        playback.toggleMute()
        try await rig.socket.push(.stopPlayback)
        try await device.confirmPrivacy(false)
        #expect(playback.isPaused && playback.isMuted)
        #expect(!playback.privateEndpoints.contains(host))
        #expect(output.player.pending.isEmpty)
        await device.close()
    }
}
