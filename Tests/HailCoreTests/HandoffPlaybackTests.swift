import AVFAudio
import Foundation
import HailProtocol
import Testing
@testable import HailCore

/// Scripted transport and renderer only. The retiring graph can lose its final callback or reject reactivation.
@MainActor
@Suite(.serialized) struct HandoffPlaybackTests {
    @Test(arguments: [true, false], [true, false])
    func privacyStopDoesNotResumeTheRetiredOutput(stopArrives: Bool, pauseFirst: Bool) async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        let graph = HandoffGraph()
        let player = PCM16AudioPlayer(retiring: graph, activate: {
            if graph.retiring { throw CancellationError() }
        })
        let playback = ReplyPlaybackController(player: player)
        try await takeOver(device, playback: playback)
        let socket = device.rig.socket
        // An earlier pause leaves the handoff acknowledgement queued with no audible start.
        if pauseFirst { playback.togglePause() }
        let old = try await sendReply(on: socket, clip: true)
        try await waitUntil { @MainActor in playback.queue.first?.replyID == old.id }
        if !pauseFirst { playback.togglePause() }
        #expect(!playback.isReplyAudioOutputBusy && graph.pending.isEmpty == pauseFirst)
        graph.retiring = true
        try await cyclePrivacy(device, stopArrives: stopArrives)
        graph.retiring = false
        try #require(!playback.isPaused)
        #expect(playback.privateEndpoints.isEmpty && playback.queue.isEmpty)
        try await socket.push(FrameCoding.encode(idleAudio(old, sequence: 0, final: true, byte: 9).frame))
        try await verifyFreshAudio(device, playback: playback, graph: graph)
        await device.close()
    }

    @Test func rebindingWithNoFinalCallbackCannotStrandThePrivacyExitClip() async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        let graph = HandoffGraph()
        let player = PCM16AudioPlayer(retiring: graph, activate: {})
        let playback = ReplyPlaybackController(player: player)
        try await takeOver(device, playback: playback)
        try await cyclePrivacy(device, stopArrives: true)
        let clip = try await sendReply(on: device.rig.socket, clip: true)
        try await waitUntil { @MainActor in playback.activeKey?.replyID == clip.id }
        let late = try #require(graph.pending.last)
        graph.borrowed = true
        player.route(through: nil) // The retiring capture drops every buffer, with no dataPlayedBack callback.
        try await waitUntil { @MainActor in playback.activeKey == nil }
        try await verifyFreshAudio(device, playback: playback, graph: graph, late: late)
        await device.close()
    }

    private func takeOver(_ device: StickyAmbientDevice, playback: ReplyPlaybackController) async throws {
        let rig = device.rig
        rig.capabilities.append("receive_replies")
        rig.store.wireReplyPlayback(playback)
        try await device.connect()
        try await rig.drop()
        try await rig.reconnect(mode: .duckMode(on: false))
        try await device.refresh()
        rig.store.onAmbientMovedHere = { [weak device] host, kind in device?.owner.movedHere(from: kind, host: host) }
        await device.owner.moveConversationHere(for: try device.binding)
        #expect(try await !device.nextSegment().isResume)
        try await rig.socket.push(.ambientMovedHere(from: "mac"))
        try await waitUntil { @MainActor in device.owner.handoff == .movedHere(from: "mac") }
    }

    private func cyclePrivacy(_ device: StickyAmbientDevice, stopArrives: Bool) async throws {
        let store = device.rig.store, host = device.rig.endpoint.id
        let diagnostics = DeviceDiagnostics(defaults: device.defaults)
        diagnostics.setEnabled(true)
        device.owner.diagnostics = diagnostics
        try await store.setPrivacy(on: true, host: host)
        try await device.confirmPrivacy(true)
        try await waitUntil { @MainActor in !device.owner.isOn }
        #expect(device.owner.listeningState == .stopped(.privacyStop))
        if stopArrives { try await device.rig.socket.push(.stopPlayback) }
        try await store.setPrivacy(on: false, host: host)
        try await device.confirmPrivacy(false)
        try await device.refresh()
        #expect(device.owner.isListening && device.capture.startCount == 2)
        #expect(try await device.nextSegment().isResume)
        let events = try #require(diagnostics.nextBatch()?.events)
        let stop = try #require(events.firstIndex { $0.name == .ambientStop })
        #expect(events[stop].fields[.reason] == .token("binding_changed"))
        #expect(events.dropFirst(stop + 1).contains { $0.name == .ambientStart })
    }

    private func sendReply(on socket: ScriptedSocket, clip: Bool) async throws -> ReplyDescriptor {
        var reply = idleReply()
        if !clip {
            reply.requestID = UUID()
            try await socket.push(FrameCoding.encode(firstAudioText(reply).frame))
        }
        try await socket.push(FrameCoding.encode(idleAudio(reply, sequence: 0, final: clip, byte: 1).frame))
        if !clip {
            try await socket.push(FrameCoding.encode(idleAudio(reply, sequence: 1, final: true, byte: 2).frame))
        }
        return reply
    }

    private func verifyFreshAudio(_ device: StickyAmbientDevice, playback: ReplyPlaybackController,
                                  graph: HandoffGraph, late: (@MainActor @Sendable () -> Void)? = nil) async throws {
        let diagnostics = DeviceDiagnostics(defaults: device.defaults)
        diagnostics.currentAudioRoute = { nil }
        diagnostics.setEnabled(true)
        diagnostics.watch(playback)
        for clip in [false, true, false, false, true] {
            let fresh = try await sendReply(on: device.rig.socket, clip: clip)
            try await waitUntil { @MainActor in
                playback.activeKey?.replyID == fresh.id && diagnostics.lastPlayback.busy
                    && playback.canReplayLatest
            }
            late?()
            #expect(playback.isReplyAudioOutputBusy && !graph.pending.isEmpty)
            graph.drain()
            try await waitUntil { @MainActor in !diagnostics.lastPlayback.busy }
        }
        let events = try #require(diagnostics.nextBatch()?.events)
        #expect(events.filter { $0.name == .replyPlaybackStart }.count == 5)
        #expect(events.filter { $0.name == .replyPlaybackEnd }.count == 5)
        #expect(playback.queue.isEmpty)
    }
}

final class HandoffGraph: ReplyAudioRenderingResource, PCM16PlaybackGraph {
    @MainActor var borrowed = false
    @MainActor var retiring = false
    @MainActor var isStandalone: Bool { !borrowed }
    @MainActor var isRunning = true
    @MainActor var isPlaying = false
    @MainActor var volume: Float = 1
    @MainActor var pending: [@MainActor @Sendable () -> Void] = []

    @MainActor func start() { isRunning = true }
    @MainActor func stopIdle() { isRunning = false }
    @MainActor func play() { isPlaying = true }
    @MainActor func pause() { isPlaying = false }
    @MainActor func clearNode(reset: Bool) { pending.removeAll(); isPlaying = false }
    @MainActor func hasEngine(_ capture: AVAudioEngine?) -> Bool { !borrowed && capture == nil }
    @MainActor func route(through capture: AVAudioEngine?, format: AVAudioFormat) { borrowed = capture != nil }
    @MainActor func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @MainActor @Sendable () -> Void) {
        pending.append(played)
    }
    @MainActor func playFirst(_ count: Int) {
        for _ in 0..<count { pending.removeFirst()() }
    }
    @MainActor func drain() {
        #expect(isPlaying && volume > 0)
        while !pending.isEmpty { pending.removeFirst()() }
    }
}
