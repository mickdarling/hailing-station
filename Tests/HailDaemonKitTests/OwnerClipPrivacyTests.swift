#if os(macOS)
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .frozenGuardBudget) struct OwnerClipPrivacyTests {
    @Test func provenPrivateInputIsHeardByTheChildButNeverAdmittedToTheClip() {
        let duck = AmbientDuckControl()
        func publicPCM() -> Bool { duck.withPCMAdmission(\.publicForClip) }
        #expect(!publicPCM())
        let publicStart = Data(#"{"duck":{"version":3}}"#.utf8)
        #expect(duck.observe(started: publicStart, write: { _ in true }) == .kept)
        #expect(publicPCM())
        #expect(duck.report(true, write: { _ in true }))
        #expect(!duck.mayHearAudio && !publicPCM())
        #expect(duck.acknowledge() == .counted)
        #expect(duck.mayHearAudio && !publicPCM())
        #expect(!duck.report(false, write: { _ in false }))
        #expect(!publicPCM())
        #expect(duck.report(false, write: { _ in true }))
        #expect(!publicPCM())
        duck.confirmPublic()
        #expect(publicPCM())
    }

    @Test func aSupersededExitConfirmationCannotMakeALaterExitPublic() {
        let duck = AmbientDuckControl()
        let start = Data(#"{"duck":{"version":3}}"#.utf8)
        _ = duck.observe(started: start, write: { _ in true })
        for _ in 0..<2 {
            #expect(duck.report(true, write: { _ in true }))
            #expect(duck.acknowledge() == .counted)
            #expect(duck.report(false, write: { _ in true }))
            #expect(!duck.withPCMAdmission(\.publicForClip))
        }
        // No correlation token identifies this as the first or second off.
        duck.confirmPublic()
        #expect(!duck.withPCMAdmission(\.publicForClip))
    }

    @Test(arguments: [#"{"duck":{"version":3,"private":true}}"#, #"{"duck":{"version":3,"private":"unknown"}}"#,
                      #"{"duck":{"version":2}}"#])
    func unexpectedOrUnknownStartCannotSupplyAClip(_ line: String) {
        let duck = AmbientDuckControl()
        _ = duck.observe(started: Data(line.utf8), write: { _ in true })
        #expect(!duck.withPCMAdmission(\.publicForClip))
    }

    @Test func pendingEntryDiscardsPublicPrefixAndPrivateRequestsAreRefused() async throws {
        // This child accepts the duck write but never acks. Its pending entry must already have erased the clip.
        let started = AmbientPrivacySwitchTests.script()
        let rig = try await DuckRig(script: started.replacingOccurrences(of: FakeRightyo.ackingControl(),
                                                                        with: "cat <&3 > control.txt &"))
        defer { rig.close() }
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let router = rig.env.router
        try #require(await eventually { router.activePipeline?.childStarted == true })
        let connection = try #require(rig.connection())
        let clip = try OwnerClip(seconds: 15, name: "example", home: home.root)
        try router.reserveOwnerClip(clip)
        try router.armOwnerClip(clip)
        let second = try OwnerClip(seconds: 1, name: "other", home: home.root)
        #expect(throws: OwnerClip.Failure.busy) { try router.reserveOwnerClip(second) }
        let pipeline = try #require(router.activePipeline)
        let before = pipeline.counters.writtenBytes
        router.ambientAudio(.segment(stream: rig.stream, sequence: 1, bytes: Data(repeating: 23, count: 320)))
        try #require(await eventually { pipeline.counters.writtenBytes >= before + 320 })
        router.ambientPrivacy(true, connection: connection)
        #expect(!pipeline.hearsAudio)
        let result = await clip.result()
        #expect(result.reason == "privacy" && result.bytes >= 320)
        router.releaseOwnerClip(clip)
        #expect(throws: OwnerClip.Failure.privacy) { try router.reserveOwnerClip(second) }
        #expect(!FileManager.default.fileExists(atPath: home.output.path))
        router.ambientPrivacy(false, connection: connection)
        await rig.finish()
    }

    @Test func unstartedChildOtherConnectionPrearmAndModeChangeFailClosed() async throws {
        let hold = "while [ ! -f ready ]; do /bin/sleep 0.02; done\n"
        let rig = try await DuckRig(script: hold + AmbientPrivacySwitchTests.script())
        defer { rig.close() }
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let router = rig.env.router
        let clip = try OwnerClip(seconds: 15, name: "example", home: home.root)
        try #require(await eventually { router.activePipeline != nil })
        #expect(throws: OwnerClip.Failure.privacy) { try router.reserveOwnerClip(clip) }
        try Data().write(to: rig.fake.directory.appendingPathComponent("ready"))
        try #require(await eventually { router.activePipeline?.childStarted == true })
        try router.reserveOwnerClip(clip)
        try router.armOwnerClip(clip)
        let connection = try #require(rig.connection())
        _ = router.setMedia(true, connection: connection, reason: "voice")
        #expect(await clip.result().reason == "modeChanged")
        router.releaseOwnerClip(clip)
        let next = try OwnerClip(seconds: 15, name: "other", home: home.root)
        try router.reserveOwnerClip(next)
        try router.armOwnerClip(next)
        router.ambientPrivacyPreArm(connection: UUID())
        #expect(await next.result().reason == "privacy")
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.directory.path).isEmpty)
        await rig.finish()
    }
}
#endif
