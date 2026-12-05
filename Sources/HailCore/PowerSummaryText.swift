import Foundation

/// Fixed UTC dates, mode labels and POSIX numbers keep the copied text independent of device settings.
public enum PowerSummaryText {
    public static func render(_ rollup: PowerRollup) -> String {
        let format = Date.ISO8601FormatStyle().year().month().day().dateSeparator(.dash)
        let start = rollup.range.lowerBound.formatted(format)
        let end = rollup.range.upperBound.formatted(format)
        let rows = rollup.estimates.map { estimate in
            let rate = estimate.percentPerHour.map { "\(decimal($0))%/hour" } ?? "not enough data"
            return "\(label(estimate.mode)): \(rate) (\(decimal(estimate.unpluggedHours)) hours unplugged)"
        }
        return (["Power summary (UTC): \(start) to \(end)"] + rows).joined(separator: "\n")
    }

    private static func decimal(_ value: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func label(_ mode: PowerMode) -> String {
        switch mode {
        case .ambientOn: "Ambient on"
        case .ambientOff: "Ambient off"
        case .privacy: "Privacy"
        case .media: "Media"
        }
    }
}
