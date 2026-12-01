/// A contiguous window of interleaved PCM. Positions and capacity are per channel.
struct EchoPCMRing {
    enum Failure: Error, Equatable {
        case invalidCapacity, invalidSpan, discontinuity, missingHistory
    }

    // Bound both storage and allocation even when configuration comes from unchecked integers.
    private static let maximumStoredSamples = 1_048_576

    let format: EchoPCMFormat
    let capacity: Int
    private(set) var retained: Range<Int64>?
    private var storage: [Int16]

    init(format: EchoPCMFormat, capacity: Int) throws(Failure) {
        guard format.sampleRate > 0, format.channels > 0, capacity > 0,
              capacity <= Self.maximumStoredSamples / format.channels else { throw .invalidCapacity }
        self.format = format
        self.capacity = capacity
        storage = Array(repeating: 0, count: capacity * format.channels)
    }

    /// Returns the number of per-channel samples evicted, including any discarded prefix of this input.
    @discardableResult
    mutating func append(_ frame: EchoPCMFrame) throws(Failure) -> Int {
        guard frame.format == format, let end = frame.endSample else { throw .invalidSpan }
        return try append(frame.startSample..<end, samples: frame.samples)
    }

    @discardableResult
    mutating func appendSilence(startSample: Int64, sampleCount: Int) throws(Failure) -> Int {
        let (end, overflow) = startSample.addingReportingOverflow(Int64(sampleCount))
        guard sampleCount > 0, !overflow else { throw .invalidSpan }
        return try append(startSample..<end, samples: nil)
    }

    func read(_ span: Range<Int64>) throws(Failure) -> EchoPCMFrame {
        guard !span.isEmpty else { throw .invalidSpan }
        guard let retained, span.lowerBound >= retained.lowerBound, span.upperBound <= retained.upperBound else {
            throw .missingHistory
        }
        var samples: [Int16] = []
        samples.reserveCapacity(Int(span.upperBound - span.lowerBound) * format.channels)
        for position in span {
            try appendGroup(at: position, into: &samples)
        }
        return EchoPCMFrame(format: format, startSample: span.lowerBound, samples: samples)
    }

    func appendGroup(at position: Int64, into samples: inout [Int16]) throws(Failure) {
        guard retained?.contains(position) == true else { throw .missingHistory }
        let index = storageIndex(at: position)
        samples.append(contentsOf: storage[index..<(index + format.channels)])
    }

    mutating func reset() {
        retained = nil
    }

    private mutating func append(_ span: Range<Int64>, samples: [Int16]?) throws(Failure) -> Int {
        if let retained, retained.upperBound != span.lowerBound { throw .discontinuity }

        // Each append entry point has already checked that its span has a positive, representable length.
        let incoming = Int(span.upperBound - span.lowerBound)
        let previous = retained.map { Int($0.upperBound - $0.lowerBound) } ?? 0
        let kept = min(incoming, capacity)
        let firstWritten = span.upperBound - Int64(kept)
        for position in firstWritten..<span.upperBound {
            let destination = storageIndex(at: position)
            if let samples {
                let source = Int(position - span.lowerBound) * format.channels
                for channel in 0..<format.channels {
                    storage[destination + channel] = samples[source + channel]
                }
            } else {
                for channel in 0..<format.channels {
                    storage[destination + channel] = 0
                }
            }
        }

        let retainedCount = kept + min(previous, capacity - kept)
        retained = (span.upperBound - Int64(retainedCount))..<span.upperBound
        // Subtract the retained old samples before adding the skipped prefix to avoid overflow.
        return incoming - kept + (previous - (retainedCount - kept))
    }

    private func storageIndex(at position: Int64) -> Int {
        let remainder = Int(position % Int64(capacity))
        let index = remainder < 0 ? remainder + capacity : remainder
        return index * format.channels
    }
}
