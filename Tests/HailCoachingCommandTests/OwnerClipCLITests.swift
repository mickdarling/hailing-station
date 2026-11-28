import Darwin
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit
@testable import haild

@Suite struct OwnerClipCLITests {
    private final class TestBundle: NSObject {}

    private static let savedNotices = """
    {"delivered":0,"ownerClip":{"phase":"requested","reason":"owner","durationMS":1000,"bytes":0}}
    {"delivered":0,"ownerClip":{"phase":"ended","reason":"saved","durationMS":1000,"bytes":320}}

    """

    @Test func durationAndNameAreRequiredAndSocketIsOptional() throws {
        let (request, socket) = try clipOptions(["--name", "sample", "--seconds", "15"])
        #expect(request.name == "sample" && request.seconds == 15)
        #expect(socket == LocalReplyEndpoint.standardSocket())
        for args in [["--seconds", "2", "--out", "other"], ["--name", "a", "--name", "b"],
                     ["--seconds", "1", "--name", "ok", "--path", "elsewhere"],
                     ["--seconds", "1", "--name", "ok", "--socket"],
                     ["--seconds", "1", "--name", "ok", "--socket", ""]] {
            #expect(throws: ReplyCommandError.self) { try clipOptions(args[...]) }
        }
    }

    @Test(arguments: [true, false])
    func commandEntryPointUsesOnlyAnOwnerSocket(_ ownerOnly: Bool) async throws {
        let rig = try VoiceGuardsCLIRig(setting: .on)
        defer { rig.cleanUp() }
        let socket = rig.directory.appendingPathComponent("custom.sock")
        let stub = try VoiceGuardsReplyStub(socket: socket, reply: Self.savedNotices)
        try await stub.start()
        do {
            if !ownerOnly { try #require(chmod(socket.path, 0o660) == 0) }
            let (code, output) = try await runRecordClip(socket: socket, directory: rig.directory)
            #expect(code == (ownerOnly ? 0 : 1))
            let expected = ownerOnly ? "Recording ended. Saved 320 bytes of PCM." : "Recording outcome unknown."
            #expect(output.contains(expected))
            #expect(await stub.requestCount == (ownerOnly ? 1 : 0))
        } catch {
            await stub.stop()
            throw error
        }
        await stub.stop()
    }

    private func runRecordClip(socket: URL, directory: URL) async throws -> (Int32, String) {
        let process = Process()
        // SwiftPM can load the test bundle in a toolchain runner. Use the binary built beside that bundle.
        let products = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
        process.executableURL = products.appendingPathComponent("haild")
        process.arguments = ["record-clip", "--seconds", "1", "--socket", socket.path, "--name", "test"]
        process.environment = ["HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
                               "HAIL_CONFIG_DIR": directory.path, "TMPDIR": directory.path]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardError = output
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        return (code, String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
    }

    @Test func theStartNoticeIsVisibleBeforeTheDaemonCanReceiveTheRequest() async throws {
        let rig = try VoiceGuardsCLIRig(setting: .on)
        defer { rig.cleanUp() }
        let socket = rig.directory.appendingPathComponent("replies.sock")
        let stub = try VoiceGuardsReplyStub(socket: socket, reply: Self.savedNotices)
        try await stub.start()
        let output = Mutex<[String]>([])
        let noticeArrived = AsyncStream<Void>.makeStream()
        let allowRequest = DispatchSemaphore(value: 0)
        let recording = Task {
            try await recordClip(["--seconds", "1", "--name", "test", "--socket", socket.path]) { message in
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
            try await recordClip(["--seconds", "1", "--name", "test", "--socket", socket.path]) { message in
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
