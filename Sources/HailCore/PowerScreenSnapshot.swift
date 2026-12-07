public import Foundation

/// The readings displayed together when the Power screen opens or reloads after Clear.
public struct PowerScreenSnapshot: Sendable {
    public struct Value: Equatable, Sendable {
        public let text: String
        public let spoken: String

        fileprivate init(_ amount: Double, unit: String, spokenUnit: String, locale: Locale) {
            let number = amount.formatted(.number.precision(.fractionLength(1)).locale(locale))
            text = "\(number)\(unit)"
            spoken = "\(number) \(spokenUnit)"
        }
    }

    public struct Daily: Sendable {
        public let backgroundAudio: Value?
        public let cpu: Value?
        public let network: Value?

        fileprivate init(_ metrics: PowerDailyMetrics, locale: Locale) {
            backgroundAudio = Self.value(metrics.backgroundAudioSeconds, per: 3_600, unit: "h",
                                         spokenUnit: "hours", locale: locale)
            cpu = Self.value(metrics.cpuSeconds, per: 60, unit: "min", spokenUnit: "minutes", locale: locale)
            let transfers = [metrics.cellularUploadBytes, metrics.cellularDownloadBytes,
                             metrics.wifiUploadBytes, metrics.wifiDownloadBytes].compactMap { $0 }
            network = Self.value(transfers.isEmpty ? nil : transfers.reduce(0, +), per: 1_000_000, unit: "MB",
                                 spokenUnit: "megabytes", locale: locale)
        }

        private static func value(
            _ amount: Double?, per unitSize: Double, unit: String, spokenUnit: String, locale: Locale
        ) -> Value? {
            guard let amount, amount.isFinite, amount >= 0 else { return nil }
            return Value(amount / unitSize, unit: " \(unit)", spokenUnit: spokenUnit, locale: locale)
        }
    }

    public let rollup: PowerRollup
    public let yesterday: Daily?
    private let locale: Locale

    init(samples: [PowerSample], metrics: [PowerDailyMetrics], now: Date, calendar: Calendar, locale: Locale) {
        rollup = PowerRollup(samples: samples, now: now)
        self.locale = locale
        let today = calendar.startOfDay(for: now)
        guard let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: today) else {
            yesterday = nil
            return
        }
        // A collection that ends at midnight belongs to the day that just finished.
        let candidates = metrics.compactMap { metrics -> (ClosedRange<Date>, PowerDailyMetrics)? in
            guard let period = metrics.period, period.upperBound > yesterdayStart, period.upperBound <= today else {
                return nil
            }
            return (period, metrics)
        }
        let latest = candidates.max { lhs, rhs in
            (lhs.0.upperBound, lhs.0.lowerBound) < (rhs.0.upperBound, rhs.0.lowerBound)
        }
        yesterday = latest.map { Daily($0.1, locale: locale) }
    }

    public func rate(for estimate: PowerRollup.ModeEstimate) -> Value? {
        estimate.percentPerHour.map { Value($0, unit: "%/h", spokenUnit: "percent per hour", locale: locale) }
    }
}

extension PowerTelemetryStore {
    /// Read both archives in one store submission so a Clear cannot land between them.
    public func loadScreen(
        now: Date = .now, calendar: Calendar = .current, locale: Locale = .current
    ) -> Task<PowerScreenSnapshot, any Error> {
        enqueue { archive in
            try PowerScreenSnapshot(samples: archive.load(now: now), metrics: archive.loadDailyMetrics(now: now),
                                    now: now, calendar: calendar, locale: locale)
        }
    }
}
