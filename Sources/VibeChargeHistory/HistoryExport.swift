import Foundation
import VibeChargeCore

/// CSV rendering for `vcharge history --csv`.
public enum HistoryCSV {
    /// Header `time,<metric>` then one `ISO-8601 UTC time,value` line per point, each line ending in "\n".
    /// Times are whole seconds (e.g. `2026-01-01T00:00:00Z`); values are locale-independent, integral values
    /// without a decimal part, others rounded to 3 decimals (e.g. `80`, `-12.345`).
    public static func render(_ series: HistorySeries) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        var output = "time,\(series.metric.rawValue)\n"
        for point in series.points {
            output += "\(formatter.string(from: point.date)),\(formatValue(point.value))\n"
        }
        return output
    }

    static func formatValue(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        let rounded = (value * 1000).rounded() / 1000
        if rounded == rounded.rounded(), abs(rounded) < 1e15 {
            return String(Int64(rounded))  // also turns -0.0 into "0"
        }
        return "\(rounded)"
    }
}

/// Summary statistics of a series (for `vcharge history --json` and widgets).
/// `average` is the unweighted mean of the series' points (bucket means when the series was downsampled).
public struct HistorySummary: Codable, Sendable, Equatable {
    public var metric: HistoryMetric
    public var count: Int
    public var min: Double?
    public var max: Double?
    public var average: Double?
    public var latest: Double?
    public var latestDate: Date?
    public var firstDate: Date?

    public init(metric: HistoryMetric, count: Int, min: Double?, max: Double?, average: Double?,
                latest: Double?, latestDate: Date?, firstDate: Date?) {
        self.metric = metric; self.count = count; self.min = min; self.max = max; self.average = average
        self.latest = latest; self.latestDate = latestDate; self.firstDate = firstDate
    }

    /// Summarises `series`. All statistics are nil for an empty series. `latest` is the value of the point
    /// with the greatest date.
    public init(_ series: HistorySeries) {
        let values = series.points.map(\.value)
        let newest = series.points.max { $0.date < $1.date }
        self.init(metric: series.metric,
                  count: values.count,
                  min: values.min(),
                  max: values.max(),
                  average: values.isEmpty ? nil : values.reduce(0, +) / Double(values.count),
                  latest: newest?.value,
                  latestDate: newest?.date,
                  firstDate: series.points.min { $0.date < $1.date }?.date)
    }
}
