import Foundation
import HailProtocol
import Testing

@Suite struct FrameCodingReuseTests {
    @Test func concurrentFrameEncodesMatchFreshEncoders() async throws {
        let frames = (0..<32).map { index in
            Frame(
                timestamp: Int64(index), target: "tmux:/demo", source: "terminal",
                payload: .audio(AudioPayload(
                    codec: .pcm16, sampleRate: 16_000, channels: 1, sequence: index,
                    bytes: Data(repeating: UInt8(index), count: (index + 1) * 2)
                ))
            )
        }
        let canonical = try frames.map { try FrameCoding.encoder().encode($0) }
        let separate = FrameCoding.encoder()
        separate.outputFormatting = .prettyPrinted
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for (frame, expected) in zip(frames, canonical) {
                        let encoded = try FrameCoding.encode(frame)
                        #expect(encoded == expected)
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}
