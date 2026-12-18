import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct AmbientContinuityTests {
    @Test(arguments: ["stream idle", "reconnect overlap"])
    func hostWaitRetainsIntentAndDiscardsGapAudio(reason: String) async throws {
        let rig = try AmbientReconnectRig()
        let wait = SleepGate()
        rig.controller.reconnect.sleep = { try await wait.sleep($0) }
        try await rig.start()
        if reason == "reconnect overlap" {
            try await rig.drop()
            try await rig.reconnect()
            try await rig.waitForAcceptancePing()
        } else {
            try await rig.feed()
        }
        try await waitUntil { try await !audioFrames(rig.socket).isEmpty }
        let original = try rig.currentBinding()
        let intent = rig.controller.listeningState
        let old = try #require(try await audioFrames(rig.socket).first)
        guard case .audio(let first) = old.payload else { throw SocketTestError.unavailable }
        try await rig.socket.push(.error(code: .notAllowed, message: "ambient stopped: " + reason))
        try await waitUntil { await wait.isWaiting() }
        #expect(rig.controller.reconnect.isPending && rig.controller.listeningState == intent)
        let discarded = rig.capture.discardedCount
        for _ in 0..<29 { try rig.capture.yield(sineBuffer()) }
        #expect(rig.capture.discardedCount == discarded + 29)
        await wait.fire()
        try await waitUntil { @MainActor in
            try rig.capture.yield(sineBuffer())
            return !rig.controller.reconnect.isPending
        }
        let next = try await audioFrames(rig.socket).compactMap { frame -> AudioPayload? in
            guard case .audio(let audio) = frame.payload, audio.streamID != first.streamID else { return nil }
            return audio
        }
        let resumed = try #require(next.first)
        #expect(resumed.isResume && resumed.sequence == 0)
        #expect(rig.controller.binding == original && rig.controller.listeningState == intent)
        #expect(rig.capture.startCount == 1 && rig.capture.stopCount == 0 && rig.unexpected.isEmpty)
        await rig.close()
    }

    @Test(arguments: [false, true])
    func ownerAndPrivacyVetoDuringIdleCannotReopenAudio(privacy: Bool) async throws {
        let rig = try AmbientReconnectRig()
        let wait = SleepGate()
        rig.controller.reconnect.sleep = { try await wait.sleep($0) }
        try await rig.start()
        try await rig.feed()
        try await waitUntil { try await !audioFrames(rig.socket).isEmpty }
        try await rig.socket.push(.error(code: .notAllowed, message: "ambient stopped: stream idle"))
        try await waitUntil { await wait.isWaiting() }
        let count = try await audioFrames(rig.socket).count
        if privacy {
            try await rig.store.setPrivacy(on: true, host: rig.endpoint.id)
        } else {
            await rig.controller.turnOff()
        }
        await wait.fire()
        try await waitUntil { @MainActor in !rig.controller.isOn && rig.released == 1 }
        #expect(rig.controller.listeningState == .stopped(privacy ? .privacyStop : .ownerOff))
        #expect(try await audioFrames(rig.socket).count == count)
        #expect(!rig.controller.reconnect.isPending)
        await rig.close()
    }

    @Test func suspendedTransportWinsOverAnOlderNegativeRecoveryDecision() async throws {
        let capture = FakeAudioCapture()
        let offered = SentAudio()
        let wait = SleepGate()
        let initialStreamID = Mutex<UUID?>(nil)
        let streamer = AmbientAudioStreamer(capture: capture) { audio in
            // Only the opener of a resumed stream carries isResume.
            let isInitialStream = initialStreamID.withLock { id in
                if id == nil { id = audio.streamID }
                return audio.streamID == id
            }
            if isInitialStream { throw HostConnectionFailure.notReady }
            await offered.send(audio)
        }
        var recoveryCalls = 0
        streamer.recovery = { _ in
            recoveryCalls += 1
            guard recoveryCalls == 1 else {
                Issue.record("Unexpected second recovery after transport suspension")
                return false
            }
            try? await wait.sleep(.zero)
            return false
        }
        try streamer.start()
        for _ in 0..<6 { try capture.yield(sineBuffer()) }
        try await waitUntil { await wait.isWaiting() }
        streamer.suspendTransport()
        await wait.fire()
        await settle()
        #expect(capture.stopCount == 0 && streamer.isStreaming)
        streamer.resumeTransport()
        for _ in 0..<6 { try capture.yield(sineBuffer()) }
        try await waitUntil { await !offered.payloads.isEmpty }
        await streamer.stop()
        #expect(recoveryCalls == 1)
        let first = try #require(await offered.payloads.first)
        #expect(first.isResume && first.sequence == 0 && capture.startCount == 1)
    }
}

extension AmbientContinuityTests {
    @Test(arguments: [14, 29])
    func aCoalescedBatchKeepsTheResumeOpenerAndNewestAudio(missing: Int) async throws {
        let sent = SentAudio()
        let stream = UUID()
        let limit = AmbientAudioFormat.maxBacklogChunks
        let queue = AmbientAudioSendQueue(maxPending: limit, send: { await sent.send($0) },
                                          onFailure: { _, _ in Issue.record("unexpected send failure") })
        var batch = (0..<(limit + missing)).map { ambientSegment(stream: stream, sequence: $0) }
        batch[0].isResume = true
        batch[batch.count - 1].isFinal = true
        #expect(await queue.enqueue(batch))
        await queue.waitUntilIdle()
        let audio = await sent.payloads
        #expect(await queue.droppedCount == missing)
        #expect(audio.map(\.sequence) == [0] + Array((missing + 1)..<(limit + missing)))
        #expect(audio.first?.isResume == true && audio.last?.isFinal == true)
    }
}

extension AmbientContinuityTests {
    @Test func realLossDuringIdleWaitReauthorizesOnANewGeneration() async throws {
        let rig = try AmbientReconnectRig()
        let wait = SleepGate()
        rig.controller.reconnect.sleep = { try await wait.sleep($0) }
        try await rig.start()
        let original = try rig.currentBinding()
        try await rig.feed()
        try await waitUntil { try await !audioFrames(rig.socket).isEmpty }
        try await rig.socket.push(.error(code: .notAllowed, message: "ambient stopped: stream idle"))
        try await waitUntil { await wait.isWaiting() }
        try await rig.drop()
        await wait.fire()
        try rig.discardWhileWaiting()
        try await rig.reconnect()
        let restored = try rig.currentBinding()
        #expect(original.connectionGeneration != restored.connectionGeneration)
        #expect(restored.targetID == original.targetID && restored.selection == original.selection)
        #expect(rig.controller.binding == restored && rig.controller.isOn && rig.capture.startCount == 1)
        let frame = try #require(try await audioFrames(rig.socket).first)
        guard case .audio(let payload) = frame.payload else { throw SocketTestError.unavailable }
        #expect(payload.isResume && payload.sequence == 0)
        await rig.close()
    }

    @Test func privateIdleRequiresFreshConfirmationAndTimesOutClosed() async throws {
        let rig = try AmbientReconnectRig()
        let wait = SleepGate()
        let timeout = SleepGate()
        rig.controller.reconnect.sleep = { delay in
            if delay == .seconds(5) { try await timeout.sleep(delay) } else { try await wait.sleep(delay) }
        }
        try await rig.start()
        try await rig.feed()
        try await waitUntil { try await !audioFrames(rig.socket).isEmpty }
        try await rig.confirmInitialPrivacy()
        try await rig.socket.push(.error(code: .notAllowed, message: "ambient stopped: stream idle"))
        try await waitUntil { await wait.isWaiting() }
        try rig.discardWhileWaiting()
        await wait.fire()
        try await waitUntil { await rig.retry.isWaiting() }
        let host = try await rig.privateReconnect(response: .silent)
        try await waitUntil { await timeout.isWaiting() }
        try rig.discardWhileWaiting()
        await timeout.fire()
        try await rig.expectStopped(.privacy, outcome: .failed)
        try await rig.expectNoRestoredPCM()
        await host.expectExactlyOnePrivacyOn()
        await rig.close()
    }
}
