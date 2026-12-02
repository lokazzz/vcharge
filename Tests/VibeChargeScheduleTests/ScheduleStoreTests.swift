import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeSchedule

@Suite("Persistence")
struct ScheduleStoreTests {
    private func sampleState() -> ScheduleState {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000.123456)
        return ScheduleState(
            tasks: [
                ScheduleTask(id: "a", name: "Morning", action: .setLimit(80), start: start, recurrence: .weekly, weekdays: [2, 4],
                             active: true, wake: false, timeZoneID: berlin),
                ScheduleTask(id: "b", action: .dischargeTo(50), start: start, recurrence: .monthly),
            ],
            lastHandled: ["a": start.addingTimeInterval(0.000_7)],
            history: [ScheduleRun(taskID: "a", action: .lowPowerOn, scheduledFor: start, ranAt: start.addingTimeInterval(1.5),
                                  outcome: "ok", caughtUp: true)])
    }

    @Test func fileRoundTripIsExactAndCreatesParentDirectory() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        let store = FileScheduleStore(url: url)
        let state = sampleState()
        try store.save(state)
        #expect(store.load() == state)
    }

    @Test func missingFileLoadsEmpty() {
        #expect(FileScheduleStore(url: tempURL()).load() == ScheduleState())
    }

    @Test func corruptFileLoadsEmptyAndIsBackedUp() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("{ not json".utf8)
        try garbage.write(to: url)
        let store = FileScheduleStore(url: url)
        #expect(store.load() == ScheduleState())
        #expect(try Data(contentsOf: url.appendingPathExtension("corrupt")) == garbage)
        // The engine starts with an empty schedule and can save over it.
        let e = ScheduleEngine(store: store, calendar: calendar())
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0)))
        #expect(store.load().tasks.count == 1)
    }

    @Test func wrongTopLevelTypeLoadsEmpty() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[1, 2, 3]".utf8).write(to: url)
        #expect(FileScheduleStore(url: url).load() == ScheduleState())
    }

    @Test func tolerantDecoding() throws {
        // Unknown keys are ignored, missing keys get defaults, malformed tasks are dropped.
        let json = """
        {
          "futureField": {"x": 1},
          "tasks": [
            {"id": "ok", "action": {"type": "calibrate"}, "start": 800000000, "recurrence": "daily",
             "weekdays": [], "active": true, "wake": true, "extra": "ignored"},
            {"id": "bad", "action": {"type": "teleport"}, "start": 800000000, "recurrence": "hourly",
             "weekdays": [], "active": true, "wake": true}
          ]
        }
        """
        let state = try JSONDecoder().decode(ScheduleState.self, from: Data(json.utf8))
        #expect(state.tasks.map(\.id) == ["ok"])
        #expect(state.lastHandled.isEmpty)
        #expect(state.history.isEmpty)
        #expect(state.version == ScheduleState.currentVersion)
    }

    @Test func memoryStoreRoundTrip() throws {
        let store = MemoryScheduleStore()
        try store.save(sampleState())
        #expect(store.load() == sampleState())
        #expect(store.saveCount == 1)
    }

    @Test func engineDropsMarkersOfUnknownTasksOnLoad() {
        let store = MemoryScheduleStore(ScheduleState(lastHandled: ["ghost": Date(timeIntervalSince1970: 0)]))
        let e = ScheduleEngine(store: store, calendar: calendar())
        #expect(e.list(now: Date(timeIntervalSince1970: 0)).isEmpty)
    }
}
