#if os(macOS)
import Foundation
import Testing
@testable import HailDaemonKit

@Suite(.timeLimit(.minutes(1))) struct OwnerClipStdoutRaceTests {
    @Test(arguments: ["stopped", "cancelled", "error"])
    func terminalReceiptRevokesWhileDispatchIsParkedAndStdoutIsOpen(_ phase: String) async throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let fake = try FakeRightyo("""
            /usr/bin/sed -e '$d' -e "s/formed-demo/$7/g" events.jsonl
            /bin/dd bs=2 count=1 of=prefix 2>/dev/null
            /usr/bin/sed -n -e '$p' events.jsonl |
                /usr/bin/sed -e "s/formed-demo/$7/g" -e 's/"stopped"/"\(phase)"/'
            /bin/cat >/dev/null
            """)
        defer { fake.cleanUp() }
        try fake.install(fixture: "enrolled-formed-request.jsonl")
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
        try #require(pipeline.startOwnerClip(clip))
        try #require(pipeline.send(audio: Data([23, 24]), sequence: 0).accepted)
        await pipeline.clipOutput.waitForEnd()
        #expect(try Data(contentsOf: fake.directory.appendingPathComponent("prefix")) == Data([23, 24]))
        clock.expire()
        let result = await clip.result()
        #expect(result.reason == "streamChanged" && result.bytes == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.directory.path).isEmpty)
        dispatcher.resume.continuation.finish()
        pipeline.finishInput()
        _ = await run.result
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
