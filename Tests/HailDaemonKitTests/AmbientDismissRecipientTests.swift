import Foundation
import HailProtocol
import Testing
@testable import HailDaemonKit

/// #1644. The audio queue and the request authority gate have separate cutoffs.
@Suite(.serialized, .frozenGuardBudget) struct AmbientDismissRecipientTests {
    @Test func playbackDecisionCutsAudioButKeepsTheDelayedRequest() async throws {
        let rig = try await RecipientTestRig.make()
        let session = HostSession(host: rig.host, authorizer: PersonalTerminalAuthorizer(), hostName: "mac-test",
                                  now: rig.clock.now, requestClock: rig.clock.instant)
        let connection = await session.connectionID
        defer { ReplyConnectionStopGate.forget(connection) }
        _ = await session.receive(helloFrame(capabilities: [PlaybackStop.capability]))
        _ = await session.receive(sessionFrame(payload: .control(.select(targetID: RecipientTestRig.target))))
        let playing = recipientDescriptor(try await rig.submit(on: session), audio: true)
        #expect(await session.acceptsHostReply(recipientText(playing)))
        #expect(await session.acceptsHostReply(recipientAudio(playing, sequence: 0)))
        let pending = recipientDescriptor(try await rig.submit(on: session), audio: true)
        let receipt = RightyoDismissReceipt(reason: "decision", scope: ["playback"],
                                           withdrawn: 0, alreadyDelivered: 0)
        let result = try await dismiss(receipt, on: session)
        #expect(result.frame?.payload == .control(.stopPlayback))
        #expect(result.stopped == [playing.id])
        #expect(await !session.acceptsHostReply(recipientAudio(playing, sequence: 1)))
        rig.clock.advance(25_000)
        #expect(await session.acceptsHostReply(recipientText(pending)))
        #expect(await session.acceptsHostReply(recipientAudio(pending, sequence: 0, final: true)))
    }

    @Test(arguments: [
        RightyoDismissReceipt(reason: "stop-phrase", scope: ["playback", "pending_request"],
                              withdrawn: 0, alreadyDelivered: 0),
        RightyoDismissReceipt(reason: "decision", scope: ["playback"], withdrawn: 1, alreadyDelivered: 0),
        RightyoDismissReceipt(reason: "decision", scope: ["playback"], withdrawn: 0, alreadyDelivered: 1)
    ])
    func explicitCancellationStillRevokesEarlierRequests(receipt: RightyoDismissReceipt) async throws {
        let rig = try await RecipientTestRig.make()
        let session = await rig.session()
        let connection = await session.connectionID
        defer { ReplyConnectionStopGate.forget(connection) }
        let cancelled = recipientDescriptor(try await rig.submit(on: session))
        _ = try await dismiss(receipt, on: session)
        #expect(await !session.acceptsHostReply(recipientText(cancelled)))
        let next = recipientDescriptor(try await rig.submit(on: session))
        #expect(await session.acceptsHostReply(recipientText(next)))
    }

    private func dismiss(_ receipt: RightyoDismissReceipt, on session: HostSession) async throws
        -> VoicePlaybackStopResult {
        let queue = ReplyAudioQueue()
        let connection = await session.connectionID
        queue.register(connection)
        let stop = try #require(queue.captureDismissal(receipt, connection: connection))
        let control = try #require(stop.control)
        let result = await session.stopReplyPlayback(queue: queue, stop: stop)
        ReplyConnectionStopGate.complete(control)
        queue.resolve(stop, targets: result.targets)
        return result
    }
}
