import AVFAudio
import Foundation
import HailProtocol
import Testing
@testable import HailCore

@Suite struct AmbientAudioBufferReuseTests {
    @Test func isolatedPumpsReuseBuffersAndKeepThePCMBytes() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for pump in 0..<8 {
                group.addTask { try Self.checkPump(pump) }
            }
            try await group.waitForAll()
        }
    }

    private static func checkPump(_ pump: Int) throws {
        var encoder = try AmbientAudioEncoder(streamID: UUID())
        var expected = Data()
        var payloads: [AudioPayload] = []
        var previous: AVAudioPCMBuffer?
        for index in 0..<32 {
            let frames: AVAudioFrameCount = index < 16 ? 800 : 1_600
            let buffer = try makeBuffer(frames: frames, seed: index + pump, expected: &expected)
            payloads += try encoder.encode(buffer)
            let current = try #require(encoder.outputBuffer)
            if let previous {
                if index == 16 {
                    #expect(current !== previous)
                } else {
                    #expect(current === previous)
                }
            }
            previous = current
        }
        payloads += try encoder.finish()
        let actual = payloads.reduce(into: Data()) { $0.append($1.bytes) }
        #expect(actual == expected)
    }

    private static func makeBuffer(
        frames: AVAudioFrameCount, seed: Int, expected: inout Data
    ) throws -> AVAudioPCMBuffer {
        let format = try #require(AmbientAudioFormat.outputFormat())
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.int16ChannelData?.pointee)
        for index in 0..<Int(frames) {
            let bits = UInt16(truncatingIfNeeded: (seed * 701 + index) * 65)
            samples[index] = Int16(bitPattern: bits)
            expected.append(UInt8(truncatingIfNeeded: bits))
            expected.append(UInt8(bits >> 8))
        }
        return buffer
    }
}
