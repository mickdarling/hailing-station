// swiftlint:disable file_length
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
        let stamp: AmbientEchoReferenceFeed.Stamp?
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

    struct Publication: Equatable, Sendable {
        let cursor: UInt
        let faults: UInt64
    }

    struct Drainer: Sendable {
        let ring: AmbientEchoTapRing

        fileprivate init(ring: AmbientEchoTapRing) { self.ring = ring }

        func drain(_ receive: (Event) -> Void) -> Publication? { ring.drainOwned(receive) }
    }

    private struct Span {
        let timing: Timing
        let format: AudioStreamBasicDescription
        let frames: AVAudioFrameCount
        let planeCount: Int
        let planeBytes: Int
        let dropsBefore: UInt64
        let stamp: AmbientEchoReferenceFeed.Stamp?
    }

    static let capacity = 16
    static let maximumFrames = 8_192
    // Initialize all tap and drain constants before installing callbacks. Swift static lets initialize lazily.
    private let capacity: Int
    private let maximumFrames: Int
    private let maximumChannels = 8
    private let slotBytes: Int
    private let linearPCM = kAudioFormatLinearPCM
    private let nonInterleaved = kAudioFormatFlagIsNonInterleaved
    private let overflow = Gap.overflow
    private let unsupportedBuffer = Gap.unsupportedBuffer
    private let overlappingCallback = Gap.overlappingCallback
    private let gapBits: UInt
    private let cursorStep: UInt
    private let cursorMask: UInt
    private let pcm: UnsafeMutableRawPointer
    private let release: @Sendable (UnsafeMutableRawPointer) -> Void
    private let duringDrainCopy: (@Sendable () -> Void)?
    private let spans: UnsafeMutablePointer<Span?>
    private let producer = Producer()
    private let ingress: AmbientEchoReferenceFeed.Ingress?
    private let countsDelivery: Bool
    private let closed = Atomic(false)
    private let consumed = Atomic<UInt>(0)
    private let draining = Atomic(false)
    private var dropsBeforeCallback: UInt64 = 0 // Producer-owned.
    private var lastSeenDrops: UInt64 = 0 // Consumer-owned.

    init(storage: Storage = .live, ingress: AmbientEchoReferenceFeed.Ingress? = nil, countsDelivery: Bool = false) {
        self.ingress = ingress
        self.countsDelivery = countsDelivery
        capacity = Self.capacity
        maximumFrames = Self.maximumFrames
        slotBytes = maximumFrames * maximumChannels * MemoryLayout<UInt64>.size
        gapBits = overflow.rawValue | unsupportedBuffer.rawValue
        cursorStep = (gapBits | producer.finished) + 1
        cursorMask = ~(cursorStep - 1)
        let byteCount = capacity * slotBytes
        pcm = storage.allocate(byteCount)
        pcm.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        release = storage.release
        duringDrainCopy = storage.duringDrainCopy
        spans = .allocate(capacity: capacity)
        spans.initialize(repeating: nil, count: capacity)
        assert(gapBits & producer.finished == 0 && cursorStep.nonzeroBitCount == 1)
    }

    deinit {
        spans.deinitialize(count: capacity)
        spans.deallocate()
        release(pcm)
    }

    // Only the creator of a feed ring receives its drain capability. Producer borrows cannot drain it.
    static func makeFeedRing(storage: Storage, ingress: AmbientEchoReferenceFeed.Ingress,
                             countsDelivery: Bool = false) -> Drainer {
        Drainer(ring: Self(storage: storage, ingress: ingress, countsDelivery: countsDelivery))
    }

    func withProducer(
        beforeClaim: () -> Void, afterClaim: () -> Void, beforeRelease: () -> Void,
        _ body: (borrowing AmbientEchoTapRing) -> Void
    ) {
        producer.withClaim(beforeClaim: beforeClaim, afterClaim: afterClaim, beforeRelease: beforeRelease) { drops in
            dropsBeforeCallback = drops
            body(self)
        }
    }

    func submit(_ buffer: AVAudioPCMBuffer, timing: Timing, stamp: AmbientEchoReferenceFeed.Stamp? = nil) {
        let write = producer.published.load(ordering: .relaxed)
        let cursor = write & cursorMask
        let queued = cursor &- consumed.load(ordering: .acquiring)
        // A pending buffer gap parks the cursor until the consumer takes it.
        guard write & gapBits == 0, queued < UInt(capacity) * cursorStep else {
            mark(overflow)
            return
        }
        let planes = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let slot = slot(cursor)
        guard let span = span(buffer, timing: timing, planes: planes, stamp: stamp),
              copy(planes, span: span, slot: slot) else {
            mark(unsupportedBuffer)
            return
        }
        spans[slot] = span
        producer.published.store(write &+ cursorStep, ordering: .sequentiallyConsistent)
    }
}

extension AmbientEchoTapRing {
    /// Standalone rings used by the S3a fixtures have no feed drainer.
    @discardableResult
    func drain(_ receive: (Event) -> Void) -> Publication? {
        guard ingress == nil else { return nil }
        return drainOwned(receive)
    }

    /// Pull events visible at entry in bus order. Each slot stays pinned until its PCM is owned.
    private func drainOwned(_ receive: (Event) -> Void) -> Publication? {
        guard draining.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            return nil
        }
        defer { draining.store(false, ordering: .releasing) }
        var read = consumed.load(ordering: .relaxed)
        let progress = producer.snapshot()
        let end = progress.end
        while read != end & cursorMask {
            let slot = slot(read)
            let span = spans[slot]
            let block = span.map { snapshot(slot: slot, span: $0) }
            read &+= cursorStep
            consumed.store(read, ordering: .releasing)
            if let span, let block {
                if span.dropsBefore != lastSeenDrops {
                    lastSeenDrops = span.dropsBefore
                    receive(.gap(overlappingCallback))
                }
                receive(.block(block))
            }
        }
        var gap = Gap(rawValue: 0)
        if end & gapBits != 0 {
            let old = producer.published.bitwiseAnd(~gapBits, ordering: .sequentiallyConsistent).oldValue
            gap = Gap(rawValue: old & gapBits)
        }
        if let trailingDrops = progress.trailingDrops, trailingDrops != lastSeenDrops {
            lastSeenDrops = trailingDrops
            gap.formUnion(overlappingCallback)
        }
        if !gap.isEmpty { receive(.gap(gap)) }
        return progress.faults.map { Publication(cursor: end & cursorMask, faults: $0) }
    }
}

extension AmbientEchoTapRing {
    var isClosed: Bool { closed.load(ordering: .sequentiallyConsistent) }
    func close() { closed.store(true, ordering: .sequentiallyConsistent) }

    func entryStamp() -> AmbientEchoReferenceFeed.Stamp? {
        let stamp = ingress?.stamp()
        if countsDelivery { ingress?.delivered?.increment() }
        return stamp
    }

    var publication: Publication {
        Publication(cursor: producer.published.load(ordering: .sequentiallyConsistent) & cursorMask,
                    faults: producer.faults)
    }

    private func slot(_ cursor: UInt) -> Int {
        Int((cursor / cursorStep) % UInt(capacity))
    }

    private func mark(_ gap: Gap) {
        producer.bufferFaults.wrappingAdd(1, ordering: .sequentiallyConsistent)
        producer.published.bitwiseOr(gap.rawValue, ordering: .sequentiallyConsistent)
    }

    private func span(
        _ buffer: AVAudioPCMBuffer, timing: Timing, planes: UnsafeMutableAudioBufferListPointer,
        stamp: AmbientEchoReferenceFeed.Stamp?
    ) -> Span? {
        let format = buffer.format.streamDescription.pointee
        let frames = buffer.frameLength
        let channels = Int(format.mChannelsPerFrame)
        guard format.mFormatID == linearPCM, format.mSampleRate.isFinite, format.mSampleRate > 0,
              (1...maximumFrames).contains(Int(frames)), (1...maximumChannels).contains(channels) else {
            return nil
        }
        let planeCount = format.mFormatFlags & nonInterleaved == 0 ? 1 : channels
        let planeBytes = Int(format.mBytesPerFrame) * Int(frames)
        guard planes.count == planeCount, planeBytes > 0, planeBytes * planeCount <= slotBytes else { return nil }
        return Span(timing: timing, format: format, frames: frames, planeCount: planeCount, planeBytes: planeBytes,
                    dropsBefore: dropsBeforeCallback, stamp: stamp)
    }

    private func copy(_ planes: UnsafeMutableAudioBufferListPointer, span: Span, slot: Int) -> Bool {
        let storage = pcm.advanced(by: slot * slotBytes)
        let channelsPerPlane = span.format.mChannelsPerFrame / UInt32(span.planeCount)
        // A Range iterator can allocate in unoptimized Swift builds.
        var index = 0
        while index < span.planeCount {
            let plane = planes[index]
            guard let source = plane.mData, plane.mNumberChannels == channelsPerPlane,
                  plane.mDataByteSize >= span.planeBytes else { return false }
            storage.advanced(by: index * span.planeBytes).copyMemory(from: source, byteCount: span.planeBytes)
            index += 1
        }
        return true
    }

    private func snapshot(slot: Int, span: Span) -> Block {
        let storage = pcm.advanced(by: slot * slotBytes)
        let planes = (0..<span.planeCount).map { index in
            let start = storage.advanced(by: index * span.planeBytes)
            let bytes = Array(UnsafeRawBufferPointer(start: start, count: span.planeBytes))
            if index == 0 { duringDrainCopy?() }
            return bytes
        }
        return Block(timing: span.timing, format: span.format, frameCount: span.frames, pcm: planes, stamp: span.stamp)
    }
}
