import AVFAudio
import Foundation
import Testing
@testable import HailCore

func startEchoTapTestThread(_ callback: @escaping @Sendable () -> Void) {
    // These callbacks must start even when parallel tests occupy the shared executors.
    let thread = Thread(block: callback)
    thread.stackSize = 2 * 1024 * 1024
    thread.start()
}

@MainActor
final class EchoTapFixture {
    enum StartError: Error { case synthetic }
    private var running = false
    var failStart = false
    var legacyTapCount = 0
    var installations = 0
    var feedsMade = 0
    var removals = 0
    var qualifications = 0
    var scheduledRetirements = 0
    var legacyTap: AudioEngineOperations.Tap?
    var referenceTaps: AmbientEchoReferenceCapture.Taps?

    private var captureOperations: AudioEngineOperations {
        .init(installTap: { _, tap in
            self.legacyTapCount += 1
            self.legacyTap = tap
        }, removeTap: { _ in self.legacyTap = nil }, start: { _ in
            if self.failStart { throw StartError.synthetic }
            self.running = true
        }, stop: { _ in self.running = false }, isRunning: { _ in self.running })
    }

    var referenceOperations: AmbientEchoReferenceCapture.Operations {
        .init(capture: captureOperations, install: { _, taps in
            self.installations += 1
            self.referenceTaps = taps
            return {
                self.referenceTaps = nil
                self.removals += 1
            }
        }, qualify: { _ in
            self.qualifications += 1
            return MacAmbientEchoRoute(observers: [], qualify: { .roomSpeaker })
        }, makeFeed: {
            self.feedsMade += 1
            return AmbientEchoReferenceFeed()
        }, scheduleRetirement: { _ in self.scheduledRetirements += 1 })
    }

    func disabledCapture(_ guarder: AmbientReplyEchoGuard, explicitNil: Bool) throws -> any AudioCapturing {
        let plain: @MainActor (AVAudioEngine) -> any AudioCapturing = {
            AVAudioEngineCapture(engine: $0, notificationCenter: .default, operations: self.captureOperations)
        }
        if explicitNil {
            return try guarder.ambientCapture(
                mode: .plain, referenceSink: nil, referenceOperations: referenceOperations, plainCapture: plain
            )
        }
        return try guarder.ambientCapture(mode: .plain, plainCapture: plain)
    }

    nonisolated static func buffer(frames: Int, rate: Double = 48_000, channels: UInt32 = 1) throws
        -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)))
        buffer.frameLength = UInt32(frames)
        let samples = try #require(buffer.floatChannelData)
        for channel in 0..<Int(channels) {
            for index in 0..<frames { samples[channel][index] = Float(index + channel + 1) * 0.125 }
        }
        return buffer
    }

    nonisolated static func bytes(_ buffer: AVAudioPCMBuffer) -> [UInt8] { planes(buffer).flatMap { $0 } }

    nonisolated static func planes(_ buffer: AVAudioPCMBuffer) -> [[UInt8]] {
        UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList).map {
            Array(UnsafeRawBufferPointer(start: $0.mData, count: Int($0.mDataByteSize)))
        }
    }
}
