#if os(macOS)
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.serialized, .timeLimit(.minutes(1)), .frozenGuardBudget) struct OwnerClipRouterAdmissionTests {
    @Test func aRouterHandoffParkedAcrossOffConfirmationCannotBecomeClipEligible() async throws {
        let worker = DispatchQueue(label: "synthetic.router-off")
        let rig = try await ClipRouterRig.make(worker: worker)
        defer { rig.fake.cleanUp() }
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let router = rig.env.router
        let pipeline = try #require(router.activePipeline)
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        #expect(router.setDuck(true, connection: rig.connection, reason: "device") == 1)
        #expect(router.setDuck(false, connection: rig.connection, reason: "device") == 1)
        #expect(!router.duckMode(connection: rig.connection))
        #expect(throws: OwnerClip.Failure.privacy) { try router.reserveOwnerClip(clip) }

        let admitted = ObservedCounter(), resume = DispatchSemaphore(value: 0)
        let stream = rig.stream
        let park: @Sendable () -> Void = {
            admitted.increment()
            _ = resume.wait(timeout: .now() + .seconds(30))
        }
        let handoff = Task.detached {
            AmbientRightyoRouter.$beforeAudioHandoff.withValue(park) {
                router.ambientAudio(.segment(stream: stream, sequence: 0, bytes: Data([23, 24])))
            }
        }
        defer { resume.signal() }
        await admitted.wait()
        pipeline.clipPrivacyOffReceipt.notify()
        try router.reserveOwnerClip(clip)
        try router.armOwnerClip(clip)
        resume.signal()
        await handoff.value
        rig.feed([25, 26], sequence: 1)
        worker.sync {}
        #expect(pipeline.counters.writtenBytes == 4)
        clock.expire()
        #expect(await clip.result().saved)
        #expect(try Data(contentsOf: home.output).dropFirst(44) == Data([25, 26]))
        router.releaseOwnerClip(clip)
        await rig.finish()
    }

    @Test(arguments: [MeetingProfile.meeting, .rubberDuck])
    func switchingMeetingProfilesRevokesTheClipButRenewalDoesNot(_ profile: MeetingProfile) async throws {
        let worker = DispatchQueue(label: "synthetic.meeting-profile")
        let rig = try await ClipRouterRig.make(worker: worker)
        defer { rig.fake.cleanUp() }
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let router = rig.env.router
        let other: MeetingProfile = profile == .meeting ? .rubberDuck : .meeting
        _ = router.setMeeting(on: true, profile: profile, connection: rig.connection, reason: "test")
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        try router.reserveOwnerClip(clip)
        try router.armOwnerClip(clip)
        rig.feed([1, 2], sequence: 0)
        worker.sync {}
        _ = router.setMeeting(on: true, profile: profile, connection: rig.connection, reason: "test")
        rig.feed([3, 4], sequence: 1)
        worker.sync {}
        clock.advance(.milliseconds(200))
        _ = router.setMeeting(on: true, profile: other, connection: rig.connection, reason: "test")
        rig.feed([5, 6], sequence: 2)
        worker.sync {}
        clock.expire(after: .milliseconds(800))
        #expect(await clip.result() == .init(reason: "modeChanged", milliseconds: 200, bytes: 4))
        #expect(try home.recordings().isEmpty)
        router.releaseOwnerClip(clip)
        await rig.finish()
    }
}
#endif
