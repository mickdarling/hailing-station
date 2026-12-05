import AudioToolbox
import AVFAudio
import Synchronization

/// A bounded, single-producer ring with one serialized, off-audio-thread consumer.
final class AmbientEchoTapRing: @unchecked Sendable {
    struct Timing: Equatable, Sendable {
        let hostTime: UInt64?
        let sampleTime: Int64?
        let sampleRate: Double

        init(_ time: AVAudioTime) {
            hostTime = time.isHostTimeValid ? time.hostTime : nil
            sampleTime = time.isSampleTimeValid ? time.sampleTime : nil
            sampleRate = time.sampleRate
        }
    }

    struct Block: Sendable {
        let timing: Timing
        let format: AudioStreamBasicDescription
        let frameCount: AVAudioFrameCount
        /// One byte array per native AudioBuffer, in bus order, with only the actual sample bytes.
        let pcm: [[UInt8]]
    }

    struct Gap: Sendable, Equatable, OptionSet {
        let rawValue: UInt
        static let overflow = Self(rawValue: 1)
        static let unsupportedBuffer = Self(rawValue: 2)
        static let overlappingCallback = Self(rawValue: 4)
    }

    enum Event: Sendable {
        case block(Block)
        case gap(Gap)
    }

    struct Storage: Sendable {
        let allocate: @Sendable (Int) -> UnsafeMutableRawPointer
        let release: @Sendable (UnsafeMutableRawPointer) -> Void

        static let live = Self(allocate: {
            .allocate(byteCount: $0, alignment: MemoryLayout<UInt64>.alignment)
        }, release: { $0.deallocate() })
    }

    private struct Span {
        let timing: Timing
        let format: AudioStreamBasicDescription
        let frames: AVAudioFrameCount
        let planeCount: Int
        let planeBytes: Int
    }

    static let capacity = 16
    static let maximumFrames = 8_192
    private static let maximumChannels = 8
    private static let slotBytes = maximumFrames * maximumChannels * MemoryLayout<UInt64>.size
    private static let gapBits = Gap.overflow.rawValue | Gap.unsupportedBuffer.rawValue
        | Gap.overlappingCallback.rawValue
    private static let cursorStep = gapBits + 1

    private let pcm: UnsafeMutableRawPointer
    private let release: @Sendable (UnsafeMutableRawPointer) -> Void
    private let spans = UnsafeMutablePointer<Span?>.allocate(capacity: capacity)
    // The low bits hold a coalesced gap after the last published slot. A producer leaves the write
    // cursor parked until the consumer takes the gap. Thus even a trailing overflow has an ordered marker.
    private let published = Atomic<UInt>(0)
    private let consumed = Atomic<UInt>(0)

    init(storage: Storage = .live) {
        let byteCount = Self.capacity * Self.slotBytes
        pcm = storage.allocate(byteCount)
        pcm.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        release = storage.release
        spans.initialize(repeating: nil, count: Self.capacity)
    }

    deinit {
        spans.deinitialize(count: Self.capacity)
        spans.deallocate()
        release(pcm)
    }

    func submit(_ buffer: AVAudioPCMBuffer, timing: Timing) {
        let write = published.load(ordering: .relaxed)
        let cursor = write & ~Self.gapBits
        let queued = cursor &- consumed.load(ordering: .acquiring)
        guard write == cursor, queued < UInt(Self.capacity) * Self.cursorStep else {
            mark(.overflow)
            return
        }
        let planes = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let slot = Self.slot(cursor)
        guard let span = Self.span(buffer, timing: timing, planes: planes), copy(planes, span: span, slot: slot) else {
            mark(.unsupportedBuffer)
            return
        }
        spans[slot] = span
        published.store(cursor &+ Self.cursorStep, ordering: .releasing)
    }

    // Called by the active producer before another callback may submit to this ring.
    func markOverlap() { mark(.overlappingCallback) }

    /// Pull the events visible at entry in bus order. PCM and metadata are owned by the consumer.
    /// Continuity, revocation, alignment, and availability are the consumer's responsibility.
    func drain(_ receive: (Event) -> Void) {
        var read = consumed.load(ordering: .relaxed)
        let end = published.load(ordering: .acquiring)
        while read != end & ~Self.gapBits {
            let block = snapshot(slot: Self.slot(read))
            read &+= Self.cursorStep
            consumed.store(read, ordering: .releasing)
            if let block { receive(.block(block)) }
        }
        if end & Self.gapBits != 0 {
            let gap = published.bitwiseAnd(~Self.gapBits, ordering: .acquiringAndReleasing).oldValue
            receive(.gap(Gap(rawValue: gap & Self.gapBits)))
        }
    }

    private static func slot(_ cursor: UInt) -> Int {
        Int((cursor / cursorStep) % UInt(capacity))
    }

    private func mark(_ gap: Gap) {
        published.bitwiseOr(gap.rawValue, ordering: .releasing)
    }

    private static func span(
        _ buffer: AVAudioPCMBuffer, timing: Timing, planes: UnsafeMutableAudioBufferListPointer
    ) -> Span? {
        let format = buffer.format.streamDescription.pointee
        let frames = buffer.frameLength
        let channels = Int(format.mChannelsPerFrame)
        guard format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate.isFinite, format.mSampleRate > 0,
              (1...maximumFrames).contains(Int(frames)), (1...maximumChannels).contains(channels) else {
            return nil
        }
        let planeCount = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 ? 1 : channels
        let planeBytes = Int(format.mBytesPerFrame) * Int(frames)
        guard planes.count == planeCount, planeBytes > 0, planeBytes * planeCount <= slotBytes else { return nil }
        return Span(timing: timing, format: format, frames: frames, planeCount: planeCount, planeBytes: planeBytes)
    }

    private func copy(_ planes: UnsafeMutableAudioBufferListPointer, span: Span, slot: Int) -> Bool {
        let storage = pcm.advanced(by: slot * Self.slotBytes)
        let channelsPerPlane = span.format.mChannelsPerFrame / UInt32(span.planeCount)
        for index in 0..<span.planeCount {
            let plane = planes[index]
            guard let source = plane.mData, plane.mNumberChannels == channelsPerPlane,
                  plane.mDataByteSize >= span.planeBytes else { return false }
            storage.advanced(by: index * span.planeBytes).copyMemory(from: source, byteCount: span.planeBytes)
        }
        return true
    }

    private func snapshot(slot: Int) -> Block? {
        guard let span = spans[slot] else { return nil }
        let storage = pcm.advanced(by: slot * Self.slotBytes)
        let planes = (0..<span.planeCount).map { index in
            let start = storage.advanced(by: index * span.planeBytes)
            return Array(UnsafeRawBufferPointer(start: start, count: span.planeBytes))
        }
        return Block(timing: span.timing, format: span.format, frameCount: span.frames, pcm: planes)
    }
}
