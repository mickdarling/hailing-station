public import Foundation

public struct PowerRollup: Equatable, Sendable {
    public struct ModeEstimate: Equatable, Sendable {
        public let mode: PowerMode
        public let unpluggedHours: Double
        /// Percentage points of battery charge per hour. Nil until there is a full hour of usable data.
        public let percentPerHour: Double?
    }

    private struct Total {
        var seconds: TimeInterval = 0
        var fraction: Double = 0
    }

    private static let lookback: TimeInterval = 7 * 24 * 60 * 60
    private static let secondsPerHour: TimeInterval = 60 * 60
    private static let maximumGap = 2 * secondsPerHour

    public let range: ClosedRange<Date>
    public let estimates: [ModeEstimate]

    public init(samples: [PowerSample], now: Date = .now) {
        let window = now.addingTimeInterval(-Self.lookback)...now
        range = window
        let ordered = samples.filter { window.contains($0.timestamp) }.sorted { $0.timestamp < $1.timestamp }
        var totals: [PowerMode: Total] = [:]
        for (start, end) in zip(ordered, ordered.dropFirst()) {
            let seconds = end.timestamp.timeIntervalSince(start.timestamp)
            guard seconds > 0, seconds <= Self.maximumGap,
                  start.charging == .unplugged, end.charging == .unplugged,
                  let first = start.batteryLevel, let last = end.batteryLevel, first >= last else { continue }
            // A mode-change sample is the boundary: its battery level ends the preceding mode's interval.
            totals[start.mode, default: Total()].seconds += seconds
            totals[start.mode, default: Total()].fraction += first - last
        }
        estimates = PowerMode.allCases.map { mode in
            let total = totals[mode, default: Total()]
            let hours = total.seconds / Self.secondsPerHour
            return ModeEstimate(mode: mode, unpluggedHours: hours,
                                percentPerHour: hours >= 1 ? total.fraction * 100 / hours : nil)
        }
    }
}
