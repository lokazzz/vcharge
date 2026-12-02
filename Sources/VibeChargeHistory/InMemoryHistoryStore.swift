import Foundation
import VibeChargeCore

/// Array-backed history store with the same semantics as `SQLiteHistoryStore` (throttling, metric mapping,
/// whole-second keys, bucket averaging, retention). For simulators, previews and tests.
public actor InMemoryHistoryStore: HistoryRecording {
    public nonisolated let minimumInterval: TimeInterval
    public nonisolated let retention: TimeInterval

    /// Sorted by time, unique times.
    private var rows: [HistoryRow] = []
    private var lastStoredTime: Int64?

    public init(minimumInterval: TimeInterval = 60, retention: TimeInterval = 90 * 86_400) {
        self.minimumInterval = minimumInterval
        self.retention = retention
    }

    public func record(_ telemetry: BatteryTelemetry, at date: Date) async {
        recordBatch([(date, telemetry)])
    }

    /// Applies the same throttle as `record` in array order. Returns the number of samples stored.
    @discardableResult
    public func recordBatch(_ samples: [(date: Date, telemetry: BatteryTelemetry)]) -> Int {
        var stored = 0
        for sample in samples {
            let time = HistoryMath.unixSeconds(sample.date)
            guard HistoryMath.shouldStore(time: time, lastStored: lastStoredTime, minimumInterval: minimumInterval) else { continue }
            insert(HistoryRow(time: time, telemetry: sample.telemetry))
            lastStoredTime = time
            stored += 1
        }
        return stored
    }

    private func insert(_ row: HistoryRow) {
        if let last = rows.last, last.time >= row.time {
            // Out of order (clock moved backwards): insert at the sorted position, replacing an equal key.
            var low = 0, high = rows.count
            while low < high {
                let mid = (low + high) / 2
                if rows[mid].time < row.time { low = mid + 1 } else { high = mid }
            }
            if low < rows.count, rows[low].time == row.time { rows[low] = row } else { rows.insert(row, at: low) }
        } else {
            rows.append(row)
        }
    }

    public func query(_ metric: HistoryMetric, since: Date, until: Date, maxPoints: Int) async throws -> HistorySeries {
        let lower = HistoryMath.lowerBound(since)
        let upper = HistoryMath.unixSeconds(until)
        guard lower <= upper else { return HistorySeries(metric: metric, points: []) }
        let limit = max(maxPoints, 1)

        let matching: [(time: Int64, value: Double)] = rows.compactMap { row in
            guard row.time >= lower, row.time <= upper, let value = row.value(for: metric) else { return nil }
            return (row.time, value)
        }
        guard let first = matching.first, let last = matching.last else { return HistorySeries(metric: metric, points: []) }
        if matching.count <= limit {
            return HistorySeries(metric: metric, points: matching.map {
                HistoryPoint(date: Date(timeIntervalSince1970: Double($0.time)), value: $0.value)
            })
        }

        let width = HistoryMath.bucketWidth(minTime: first.time, maxTime: last.time, maxPoints: limit)
        var points: [HistoryPoint] = []
        var bucket: Int64?
        var timeSum = 0.0, valueSum = 0.0, count = 0.0
        func flush() {
            guard count > 0 else { return }
            points.append(HistoryPoint(date: Date(timeIntervalSince1970: timeSum / count), value: valueSum / count))
        }
        for sample in matching {
            let index = (sample.time - first.time) / width
            if index != bucket {
                flush()
                bucket = index; timeSum = 0; valueSum = 0; count = 0
            }
            timeSum += Double(sample.time); valueSum += sample.value; count += 1
        }
        flush()
        return HistorySeries(metric: metric, points: points)
    }

    /// Deletes samples older than `now - retention`. A sample exactly at the cutoff is kept.
    public func prune(now: Date) async {
        let cutoff = HistoryMath.unixSeconds(now.addingTimeInterval(-retention))
        rows.removeAll { $0.time < cutoff }
    }

    public func sampleCount() -> Int { rows.count }
}
