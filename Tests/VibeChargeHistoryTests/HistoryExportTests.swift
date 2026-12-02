import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeHistory

@Suite("CSV and summary")
struct HistoryExportTests {
    @Test("CSV has a header and ISO-8601 UTC rows")
    func csv() {
        let series = HistorySeries(metric: .temperature, points: [
            HistoryPoint(date: at(0), value: 30),
            HistoryPoint(date: at(90.4), value: 31.25),
            HistoryPoint(date: at(86_400), value: -0.0001),
            HistoryPoint(date: at(86_460), value: -12.3456),
        ])
        #expect(HistoryCSV.render(series) == """
            time,temperature
            2026-01-01T00:00:00Z,30
            2026-01-01T00:01:30Z,31.25
            2026-01-02T00:00:00Z,0
            2026-01-02T00:01:00Z,-12.346

            """)
        #expect(HistoryCSV.render(HistorySeries(metric: .systemLoad, points: [])) == "time,systemLoad\n")
    }

    @Test("Summary of a series")
    func summary() throws {
        let series = HistorySeries(metric: .level, points: [
            HistoryPoint(date: at(0), value: 80),
            HistoryPoint(date: at(120), value: 70),
            HistoryPoint(date: at(60), value: 90),
        ])
        let summary = HistorySummary(series)
        #expect(summary == HistorySummary(metric: .level, count: 3, min: 70, max: 90, average: 80,
                                          latest: 70, latestDate: at(120), firstDate: at(0)))
        let data = try JSONEncoder().encode(summary)
        #expect(try JSONDecoder().decode(HistorySummary.self, from: data) == summary)
    }

    @Test("Summary of an empty series")
    func emptySummary() {
        let summary = HistorySummary(HistorySeries(metric: .cycles, points: []))
        #expect(summary.count == 0)
        #expect(summary.min == nil && summary.max == nil && summary.average == nil && summary.latest == nil)
        #expect(summary.latestDate == nil && summary.firstDate == nil)
    }
}
