#if os(macOS)
import Foundation
import HailProtocol
import Testing
@testable import HailDaemonKit

/// #1596. End only the ambient stream. Keep the original socket and its reply destination alive.
@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget)
struct AmbientPrivacyStoppedStreamTests {
    @Test(arguments: [false, true])
    func explicitOffReleasesRepliesWithZeroRuns(overSocket: Bool) async throws {
        let rig = try await AmbientPrivacySwitchTests.startedRig()
        defer { rig.close() }
        let connection = try #require(rig.connection())
        let router = rig.env.router
        try await AmbientPrivacySwitchTests.send(true, on: rig.socket)
        _ = try await AmbientPrivacySwitchTests.untilWords(rig.socket, step: "privacy confirmed")
        try await recipientSocketSend(audio(rig.stream, 1, final: true), on: rig.socket)
        _ = try await AmbientPrivacySwitchTests.untilPong(rig.socket, step: "capture ended")
        await rig.settle()
        try #require(router.liveRuns == 0 && router.activeStream == nil)
        try #require(router.duckMode(connection: connection))
        typealias Replies = AmbientPrivacyReplyTests
        #expect(await Replies.refusal(Replies.reply(Replies.descriptor(), text: "held"), on: rig) == .privacyHeld)

        if overSocket {
            try await AmbientPrivacySwitchTests.send(false, on: rig.socket)
        } else {
            #expect(router.setDuck(false, connection: connection, reason: "device") == 0)
        }
        try await AmbientPrivacyPreArmTests.until(.duckMode(on: false, reason: "device"),
                                                  on: rig.socket, step: "explicit off")
        #expect(router.duckArming(connection: connection) == nil)
        #expect(rig.details("ambient_duck").last == "on=false reason=device reported=0")
        #expect(await Replies.flowsAgain(on: rig, connection: connection))
        #expect(await Replies.refusal(Replies.reply(Replies.descriptor(), text: "after"), on: rig) == nil)
        #expect(try await rig.confirmation() == "after")
        #expect(router.liveRuns == 0)
        await rig.env.listener.stop(reason: "synthetic test complete")
    }
}
#endif
