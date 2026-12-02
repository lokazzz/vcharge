import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeHistory

@Suite("History store semantics (SQLite and in-memory)")
struct HistoryStoreTests {
    @Test("Throttles samples closer than minimumInterval to the last stored one", arguments: StoreKind.allCases)
    func throttling(kind: StoreKind) async throws {
        let store = try kind.make(minimumInterval: 60)
        for (offset, level) in [(0.0, 10), (30, 11), (59.9, 12), (60, 13), (119, 14), (120, 15), (120, 16)] {
            await store.record(telemetry(level: level), at: at(offset))
        }
        let series = try await store.query(.level, since: at(-1), until: at(1_000), maxPoints: 100)
        #expect(values(series) == [10, 13, 15])
        #expect(seconds(series) == [0, 60, 120])
    }

    @Test("A sample dated before the last stored one is stored (clock moved backwards)", arguments: StoreKind.allCases)
    func clockBackwards(kind: StoreKind) async throws {
        let store = try kind.make(minimumInterval: 60)
        await store.record(telemetry(level: 50), at: at(3_600))
        await store.record(telemetry(level: 40), at: at(0))
        await store.record(telemetry(level: 41), at: at(30))   // throttled relative to the new last (0)
        await store.record(telemetry(level: 42), at: at(60))
        let series = try await store.query(.level, since: at(0), until: at(3_600), maxPoints: 100)
        #expect(values(series) == [40, 42, 50])
        #expect(seconds(series) == [0, 60, 3_600])
    }

    @Test("Maps every telemetry field to its metric", arguments: StoreKind.allCases)
    func metricMapping(kind: StoreKind) async throws {
        let store = try kind.make()
        let sample = telemetry(level: 77, temperature: 31.5, batteryW: -8.25,
                               power: PowerFlow(adapterInW: 60.5, batteryW: 99, systemLoadW: 12.75),
                               maxCapacity: 93, cycles: 412)
        await store.record(sample, at: t0)
        let expected: [HistoryMetric: Double] = [
            .level: 77, .temperature: 31.5, .power: -8.25, .systemLoad: 12.75,
            .adapterPower: 60.5, .capacity: 93, .cycles: 412,
        ]
        #expect(Set(expected.keys) == Set(HistoryMetric.allCases))
        for (metric, value) in expected {
            let series = try await store.query(metric, since: t0, until: t0, maxPoints: 10)
            #expect(series.metric == metric)
            #expect(series.points == [HistoryPoint(date: t0, value: value)], "metric \(metric)")
        }
    }

    @Test("Battery power falls back to the power-flow battery reading", arguments: StoreKind.allCases)
    func batteryPowerFallback(kind: StoreKind) async throws {
        let store = try kind.make()
        await store.record(telemetry(power: PowerFlow(adapterInW: 0, batteryW: -5.5, systemLoadW: 5.5)), at: t0)
        let series = try await store.query(.power, since: t0, until: t0, maxPoints: 10)
        #expect(values(series) == [-5.5])
    }

    @Test("Missing and non-finite readings are skipped, also when averaging", arguments: StoreKind.allCases)
    func nilHandling(kind: StoreKind) async throws {
        let store = try kind.make(minimumInterval: 0)
        await store.record(telemetry(temperature: 30), at: at(0))
        await store.record(telemetry(temperature: nil), at: at(1))
        await store.record(telemetry(temperature: .nan), at: at(2))
        await store.record(telemetry(temperature: 34), at: at(3))
        let raw = try await store.query(.temperature, since: at(0), until: at(3), maxPoints: 10)
        #expect(values(raw) == [30, 34])
        #expect(seconds(raw) == [0, 3])
        let averaged = try await store.query(.temperature, since: at(0), until: at(3), maxPoints: 1)
        #expect(values(averaged) == [32])
        #expect(seconds(averaged) == [1.5])
        // Metrics that were never reported return no points; level is always present.
        #expect(try await store.query(.cycles, since: at(0), until: at(3), maxPoints: 10).points.isEmpty)
        #expect(try await store.query(.level, since: at(0), until: at(3), maxPoints: 10).points.count == 4)
    }

    @Test("10 000 samples downsample to 200 bucket averages", arguments: StoreKind.allCases)
    func downsampleLarge(kind: StoreKind) async throws {
        let store = try kind.make()
        let samples = (0..<10_000).map { i in (date: at(Double(i) * 60), telemetry: telemetry(temperature: Double(i))) }
        switch store {
        case let s as SQLiteHistoryStore: try await s.recordBatch(samples)
        case let s as InMemoryHistoryStore: await s.recordBatch(samples)
        default: Issue.record("unknown store")
        }
        let series = try await store.query(.temperature, since: .distantPast, until: .distantFuture, maxPoints: 200)
        // Span 599 941 s / 200 → 3 000 s buckets = 50 samples each: bucket k holds samples 50k…50k+49.
        #expect(series.points.count == 200)
        for (k, point) in series.points.enumerated() {
            let meanIndex = Double(50 * k) + 24.5
            #expect(point.value == meanIndex)
            #expect(point.date == at(meanIndex * 60))
        }
    }

    @Test("Uneven buckets: 10 samples into 3 points", arguments: StoreKind.allCases)
    func downsampleUneven(kind: StoreKind) async throws {
        let store = try kind.make()
        for i in 0..<10 { await store.record(telemetry(level: i), at: at(Double(i) * 60)) }
        // Span 541 s / 3 → 181 s buckets: {0,60,120,180} {240,300,360} {420,480,540}.
        let series = try await store.query(.level, since: at(0), until: at(540), maxPoints: 3)
        #expect(values(series) == [1.5, 5, 8])
        #expect(seconds(series) == [90, 300, 480])
        // Exactly maxPoints rows: returned raw.
        let raw = try await store.query(.level, since: at(0), until: at(540), maxPoints: 10)
        #expect(values(raw) == (0..<10).map(Double.init))
        // maxPoints below 1 is treated as 1.
        let one = try await store.query(.level, since: at(0), until: at(540), maxPoints: 0)
        #expect(values(one) == [4.5])
    }

    @Test("since and until are inclusive whole-second bounds", arguments: StoreKind.allCases)
    func bounds(kind: StoreKind) async throws {
        let store = try kind.make()
        for i in 0..<5 { await store.record(telemetry(level: i), at: at(Double(i) * 60)) }
        #expect(values(try await store.query(.level, since: at(60), until: at(180), maxPoints: 10)) == [1, 2, 3])
        #expect(values(try await store.query(.level, since: at(60.5), until: at(180.9), maxPoints: 10)) == [2, 3])
        #expect(values(try await store.query(.level, since: at(181), until: at(239), maxPoints: 10)).isEmpty)
        #expect(values(try await store.query(.level, since: at(200), until: at(100), maxPoints: 10)).isEmpty)
        #expect(values(try await store.query(.level, since: at(-100), until: at(-1), maxPoints: 10)).isEmpty)
    }

    @Test("prune keeps samples at the retention cutoff and removes older ones", arguments: StoreKind.allCases)
    func pruneBoundary(kind: StoreKind) async throws {
        let store = try kind.make(minimumInterval: 0, retention: 86_400)
        let now = at(10 * 86_400)
        for (offset, level) in [(-86_401.0, 1), (-86_400, 2), (-86_399, 3), (0, 4)] {
            await store.record(telemetry(level: level), at: now.addingTimeInterval(offset))
        }
        await store.prune(now: now)
        #expect(try await count(store) == 3)
        let series = try await store.query(.level, since: .distantPast, until: .distantFuture, maxPoints: 10)
        #expect(values(series) == [2, 3, 4])
    }

    @Test("Concurrent record and query from many tasks", arguments: StoreKind.allCases)
    func concurrency(kind: StoreKind) async throws {
        let store = try kind.make(minimumInterval: 0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask { await store.record(telemetry(level: i % 101), at: at(Double(i) * 60)) }
                if i % 10 == 0 {
                    group.addTask {
                        let series = try await store.query(.level, since: .distantPast, until: .distantFuture, maxPoints: 50)
                        #expect(series.points.count <= 50)
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try await count(store) == 200)
        let series = try await store.query(.level, since: .distantPast, until: .distantFuture, maxPoints: 1_000)
        #expect(values(series) == (0..<200).map { Double($0 % 101) })
    }

    @Test("SQLite and in-memory stores return the same series")
    func parity() async throws {
        let sqlite = try SQLiteHistoryStore(url: nil, minimumInterval: 60)
        let memory = InMemoryHistoryStore(minimumInterval: 60)
        // Deterministic irregular data with gaps, jitter and missing values.
        var samples: [(date: Date, telemetry: BatteryTelemetry)] = []
        var time = 0.0
        for i in 0..<3_000 {
            time += Double(45 + (i * 37) % 50) + (i % 97 == 0 ? 7_200 : 0)
            let temp: Double? = i % 7 == 0 ? nil : 25 + Double((i * 13) % 100) / 10
            samples.append((at(time), telemetry(level: (i * 3) % 101, temperature: temp, batteryW: Double(i % 40) - 20.5)))
        }
        let storedSQLite = try await sqlite.recordBatch(samples)
        let storedMemory = await memory.recordBatch(samples)
        #expect(storedSQLite == storedMemory)
        for metric in [HistoryMetric.level, .temperature, .power] {
            for maxPoints in [1, 7, 200, 10_000] {
                for (since, until) in [(Date.distantPast, Date.distantFuture), (at(50_000), at(150_000))] {
                    let a = try await sqlite.query(metric, since: since, until: until, maxPoints: maxPoints)
                    let b = try await memory.query(metric, since: since, until: until, maxPoints: maxPoints)
                    #expect(a.points.count == b.points.count)
                    #expect(a.points.count <= maxPoints)
                    for (p, q) in zip(a.points, b.points) {
                        #expect(abs(p.value - q.value) < 1e-9)
                        #expect(abs(p.date.timeIntervalSince(q.date)) < 1e-3)
                    }
                }
            }
        }
    }
}
