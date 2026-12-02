import Foundation
import VibeChargeCore

/// One stored sample, keyed by whole unix seconds. Shared by the SQLite and in-memory stores so both map
/// telemetry identically.
struct HistoryRow: Sendable, Equatable {
    var time: Int64
    var level: Int
    var temperature: Double?
    var batteryW: Double?
    var systemLoadW: Double?
    var adapterW: Double?
    var maxCapacity: Int?
    var cycles: Int?

    init(time: Int64, telemetry t: BatteryTelemetry) {
        self.time = time
        self.level = t.percent
        // Non-finite readings (NaN/inf) are stored as missing.
        self.temperature = Self.finite(t.temperatureC)
        // Prefer the dedicated battery power reading; fall back to the power-flow estimate when absent.
        self.batteryW = Self.finite(t.batteryPowerW ?? t.power?.batteryW)
        self.systemLoadW = Self.finite(t.power?.systemLoadW)
        self.adapterW = Self.finite(t.power?.adapterInW)
        self.maxCapacity = t.maxCapacityPercent
        self.cycles = t.cycleCount
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    func value(for metric: HistoryMetric) -> Double? {
        switch metric {
        case .level: Double(level)
        case .temperature: temperature
        case .power: batteryW
        case .systemLoad: systemLoadW
        case .adapterPower: adapterW
        case .capacity: maxCapacity.map(Double.init)
        case .cycles: cycles.map(Double.init)
        }
    }
}

enum HistoryMath {
    /// Bound for stored times (about ±31 million years), keeps all bucket arithmetic far from Int64 overflow.
    static let timeLimit: Double = 1e15

    /// Whole unix seconds (floored), clamped so extreme or non-finite dates cannot trap.
    static func unixSeconds(_ date: Date) -> Int64 {
        let t = date.timeIntervalSince1970
        if t.isNaN { return 0 }
        return Int64(min(max(t, -timeLimit), timeLimit).rounded(.down))
    }

    /// Lower query bound: the first whole second at or after `date`.
    static func lowerBound(_ date: Date) -> Int64 {
        let t = date.timeIntervalSince1970
        if t.isNaN { return 0 }
        return Int64(min(max(t, -timeLimit), timeLimit).rounded(.up))
    }

    /// Throttle rule shared by both stores: drop a sample less than `minimumInterval` after the last stored
    /// one. A sample dated *before* the last stored one (clock moved backwards) is stored, so recording never
    /// stalls waiting for the clock to catch up.
    static func shouldStore(time: Int64, lastStored: Int64?, minimumInterval: TimeInterval) -> Bool {
        guard let last = lastStored, time >= last else { return true }
        return Double(time - last) >= minimumInterval
    }

    /// Bucket width in seconds so that `[minTime, maxTime]` splits into at most `maxPoints` buckets,
    /// anchored on the first sample: bucket index = (time - minTime) / width.
    static func bucketWidth(minTime: Int64, maxTime: Int64, maxPoints: Int) -> Int64 {
        let span = maxTime - minTime + 1
        let n = Int64(max(maxPoints, 1))
        return max((span + n - 1) / n, 1)
    }
}
