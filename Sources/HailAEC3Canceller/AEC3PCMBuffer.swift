import Foundation
import HailCore

/// Pending PCM in sample order. Overlapping writes with a later start take precedence where both apply.
struct AEC3PCMBuffer {
    private struct Span {
        let interval: Range<Int64>
        let samples: [Int16]
        let diagnostics: EchoDiagnostics?
    }

    private var spans: ArraySlice<Span> = []
    private var consumedThrough = Int64.min

    mutating func append(_ samples: [Int16], in interval: Range<Int64>, diagnostics: EchoDiagnostics? = nil) {
        guard interval.upperBound > consumedThrough else { return }
        let span = Span(interval: interval, samples: samples, diagnostics: diagnostics)
        if let index = spans.lastIndex(where: { $0.interval.lowerBound <= interval.lowerBound }) {
            spans.insert(span, at: index + 1)
        } else {
            spans.insert(span, at: spans.startIndex)
        }
    }

    /// Read and retire this interval. Uncovered positions remain zero.
    mutating func take(_ interval: Range<Int64>, channels: Int) -> (samples: [Int16], diagnostics: EchoDiagnostics?) {
        var samples = [Int16](repeating: 0, count: Int(interval.upperBound - interval.lowerBound) * channels)
        var coveredThrough = interval.lowerBound
        var health: EchoDiagnostics?
        for span in spans {
            if span.interval.lowerBound >= interval.upperBound { break }
            let start = max(span.interval.lowerBound, interval.lowerBound)
            let end = min(span.interval.upperBound, interval.upperBound)
            guard start < end else { continue }
            let count = Int(end - start) * channels
            let source = Int(start - span.interval.lowerBound) * channels
            let destination = Int(start - interval.lowerBound) * channels
            samples.replaceSubrange(destination..<(destination + count), with: span.samples[source..<(source + count)])
            if start <= coveredThrough { coveredThrough = max(coveredThrough, end) }
            health = span.diagnostics
        }
        consumedThrough = interval.upperBound
        while let first = spans.first, first.interval.upperBound <= consumedThrough { spans.removeFirst() }
        // Avoid keeping the consumed prefix of an ArraySlice alive during a long run.
        if spans.isEmpty || (spans.startIndex >= 64 && spans.startIndex >= spans.count) {
            spans = ArraySlice(Array(spans))
        }
        return (samples, coveredThrough == interval.upperBound ? health : nil)
    }
}

struct AEC3ERLE {
    private var inputPower = 0.0
    private var outputPower = 0.0
    private var activeFrames = 0

    mutating func update(reference: [Int16], capturePower: Double, output: [Int16]) -> Int16? {
        // Require energy in both streams and 100 ms of consecutive activity before reporting.
        let minimumPower = 32.0 * 32.0
        guard Self.power(reference) >= minimumPower, capturePower >= minimumPower else {
            self = Self()
            return nil
        }
        if activeFrames < 10 { activeFrames += 1 }
        inputPower += 0.05 * (capturePower - inputPower)
        outputPower += 0.05 * (Self.power(output) - outputPower)
        guard activeFrames == 10 else { return nil }
        let decibels = 10 * log10(inputPower / max(outputPower, 1))
        return Int16(decibels.rounded())
    }

    static func power(_ samples: [Int16]) -> Double {
        samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
    }
}
