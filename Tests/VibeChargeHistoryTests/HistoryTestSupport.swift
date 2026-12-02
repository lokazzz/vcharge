import Foundation
import VibeChargeCore
@testable import VibeChargeHistory

/// 2026-01-01T00:00:00Z
let t0 = Date(timeIntervalSince1970: 1_767_225_600)

func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

func telemetry(level: Int = 50, temperature: Double? = nil, batteryW: Double? = nil, power: PowerFlow? = nil,
               maxCapacity: Int? = nil, cycles: Int? = nil) -> BatteryTelemetry {
    BatteryTelemetry(percent: level, isCharging: false, externalConnected: false, temperatureC: temperature,
                     batteryPowerW: batteryW, cycleCount: cycles, maxCapacityPercent: maxCapacity, power: power)
}

/// A unique temporary directory, removed when the returned closure runs.
func makeTemporaryDirectory() -> (url: URL, cleanup: @Sendable () -> Void) {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("vibecharge-history-tests-\(UUID().uuidString)", isDirectory: true)
    return (url, { try? FileManager.default.removeItem(at: url) })
}

/// Both store implementations, for tests that must hold for each.
enum StoreKind: String, CaseIterable, Sendable, CustomStringConvertible {
    case sqlite, memory
    var description: String { rawValue }

    func make(minimumInterval: TimeInterval = 60, retention: TimeInterval = 90 * 86_400) throws -> any HistoryRecording {
        switch self {
        case .sqlite: try SQLiteHistoryStore(url: nil, minimumInterval: minimumInterval, retention: retention)
        case .memory: InMemoryHistoryStore(minimumInterval: minimumInterval, retention: retention)
        }
    }
}

func count(_ store: any HistoryRecording) async throws -> Int {
    switch store {
    case let s as SQLiteHistoryStore: try await s.sampleCount()
    case let s as InMemoryHistoryStore: await s.sampleCount()
    default: fatalError("unknown store")
    }
}

func values(_ series: HistorySeries) -> [Double] { series.points.map(\.value) }
func seconds(_ series: HistorySeries) -> [Double] { series.points.map { $0.date.timeIntervalSince(t0) } }
