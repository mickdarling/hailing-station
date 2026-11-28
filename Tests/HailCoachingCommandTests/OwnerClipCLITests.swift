import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit
@testable import haild

@Suite struct OwnerClipCLITests {
    @Test func onlyDurationAndNameAreAccepted() throws {
        let request = try clipRequest(["--name", "sample", "--seconds", "15"])
        #expect(request.name == "sample" && request.seconds == 15)
        for args in [["--seconds", "2", "--out", "other"], ["--name", "a", "--name", "b"],
                     ["--seconds", "1", "--name", "ok", "--path", "elsewhere"]] {
            #expect(throws: ReplyCommandError.self) { try clipRequest(args[...]) }
        }
    }

    @Test func theStartNoticeIsVisibleBeforeTheDaemonCanReceiveTheRequest() async throws {
        let rig = try VoiceGuardsCLIRig(setting: .on)
        defer { rig.cleanUp() }
        let socket = rig.directory.appendingPathComponent("replies.sock")
        let notices = """
        {"delivered":0,"ownerClip":{"phase":"requested","reason":"owner","durationMS":1000,"bytes":0}}
        {"delivered":0,"ownerClip":{"phase":"ended","reason":"saved","durationMS":1000,"bytes":320}}

        """
        let stub = try VoiceGuardsReplyStub(socket: socket, reply: notices)
        try await stub.start()
        let output = Mutex<[String]>([])
        let noticeArrived = AsyncStream<Void>.makeStream()
        let allowRequest = DispatchSemaphore(value: 0)
        let recording = Task {
            try await recordClip(["--seconds", "1", "--name", "test"], socket: socket) { message in
                output.withLock { $0.append(message) }
                if message.hasPrefix("Recording requested") {
                    noticeArrived.continuation.finish()
                    allowRequest.wait()
                }
            }
        }
        defer { allowRequest.signal() }
        for await _ in noticeArrived.stream {}
        #expect(output.withLock { $0 } == ["Recording requested (limit 1 s)."])
        #expect(await stub.requestCount == 0)
        allowRequest.signal()
        try await recording.value
        #expect(output.withLock { $0 } == ["Recording requested (limit 1 s).",
                                           "Recording ended. Saved 320 bytes of PCM."])
        #expect(await stub.requestCount == 1)
        await stub.stop()
    }

    @Test(arguments: [false, true])
    func aFailedTerminalAuditReportsTheKnownFileOutcome(_ published: Bool) async throws {
        let rig = try VoiceGuardsCLIRig(setting: .on)
        defer { rig.cleanUp() }
        let socket = rig.directory.appendingPathComponent("replies.sock")
        let phase = published ? "publishing" : "discarded"
        let reason = published ? "auditOutcomePending" : "auditFailure"
        let notices = """
        {"delivered":0,"ownerClip":{"phase":"requested","reason":"owner","durationMS":1000,"bytes":0}}
        {"delivered":0,"ownerClip":{"phase":"\(phase)","reason":"\(reason)","durationMS":1000,"bytes":2}}

        """
        let stub = try VoiceGuardsReplyStub(socket: socket, reply: notices)
        try await stub.start()
        let output = Mutex<[String]>([])
        do {
            try await recordClip(["--seconds", "1", "--name", "test"], socket: socket) { message in
                output.withLock { $0.append(message) }
            }
            Issue.record("the CLI should fail when the terminal audit does not complete")
        } catch {
            let message = published
                ? "Recording ended and the WAV was saved. Its audit outcome is pending recovery."
                : "Recording ended and was discarded because the audit could not be written."
            #expect(String(describing: error) == message)
        }
        #expect(output.withLock { $0 } == ["Recording requested (limit 1 s)."])
        await stub.stop()
    }
}
