#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.timeLimit(.minutes(1))) struct OwnerClipStdoutRaceTests {
    @Test(arguments: ["stopped", "cancelled", "error"])
    func terminalReceiptRevokesWhileDispatchIsParkedAndStdoutIsOpen(_ phase: String) async throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let fake = try Self.terminalChild(phase)
        defer { fake.cleanUp() }
        let audio = try ClipReceiptAudioGates(directory: fake.directory)
        let dispatcher = ParkedClipDispatch()
        let pipeline = try RightyoAmbientPipeline(configuration: .init(
            executable: fake.executable, config: fake.config, target: "tmux:demo", binding: "pinned",
            connection: UUID(), allowSynthetic: true
        ), dispatcher: dispatcher)
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let run = Task { try await pipeline.run() }
        defer { dispatcher.resume.continuation.finish(); pipeline.finishInput() }
        for await _ in dispatcher.entered.stream {}
        let daemon = ClipRecordingGeneration()
        let permission = try #require(pipeline.ownerClipPermission(daemon: daemon))
        try #require(pipeline.startOwnerClip(clip, permission: permission))
        try #require(pipeline.send(audio: Data([23, 24]), sequence: 0, clipPermission: permission).accepted)
        #expect(try audio.read(audio.prefix) == Data([23, 24]))
        #expect(pipeline.counters.writtenBytes == 2)
        try audio.allowTerminal.write(contentsOf: Data([10]))
        await pipeline.clipOutput.waitForEnd()
        try #require(pipeline.send(audio: Data([25, 26]), sequence: 1, clipPermission: permission).accepted)
        #expect(try audio.read(audio.afterReceipt) == Data([25, 26]))
        #expect(pipeline.counters.writtenBytes == 4)
        clock.expire()
        let result = await clip.result()
        #expect(result == .init(reason: "streamChanged", milliseconds: 0, bytes: 2))
        #expect(try home.recordings().isEmpty)
        dispatcher.resume.continuation.finish()
        pipeline.finishInput()
        _ = await run.result
    }

    private static func terminalChild(_ phase: String) throws -> FakeRightyo {
        let fake = try FakeRightyo("""
            /usr/bin/sed -e '$d' -e "s/formed-demo/$7/g" events.jsonl |
                /usr/bin/sed -e '1s/"phase": "started"/"phase": "started", "duck": {"version": 3}/'
            /bin/dd bs=2 count=1 2>/dev/null > prefix
            IFS= read -r unused < terminal-gate
            /usr/bin/sed -n -e '$p' events.jsonl |
                /usr/bin/sed -e "s/formed-demo/$7/g" -e 's/"stopped"/"\(phase)"/'
            /bin/dd bs=2 count=1 2>/dev/null > after-receipt
            /bin/cat >/dev/null
            """)
        try fake.install(fixture: "enrolled-formed-request.jsonl")
        return fake
    }
}

private struct ClipReceiptAudioGates {
    let prefix: URL
    let afterReceipt: URL
    let allowTerminal: FileHandle

    init(directory: URL) throws {
        prefix = directory.appendingPathComponent("prefix")
        afterReceipt = directory.appendingPathComponent("after-receipt")
        let terminal = directory.appendingPathComponent("terminal-gate")
        for fifo in [prefix, afterReceipt, terminal] { try #require(mkfifo(fifo.path, 0o600) == 0) }
        let fd = open(terminal.path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        allowTerminal = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func read(_ fifo: URL) throws -> Data? {
        let reader = try FileHandle(forReadingFrom: fifo)
        defer { try? reader.close() }
        return try reader.read(upToCount: 2)
    }
}

private final class ParkedClipDispatch: RightyoAmbientDispatching, Sendable {
    let entered = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()

    func dispatch(_ request: LocalDispatchRequest) async throws -> UUID? {
        entered.continuation.finish()
        for await _ in resume.stream {}
        return UUID()
    }
}
#endif
