import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeSchedule

private func engine(_ store: any ScheduleStore = MemoryScheduleStore(), historyLimit: Int = 500) -> ScheduleEngine {
    ScheduleEngine(store: store, calendar: calendar(), historyLimit: historyLimit)
}

private let minute: TimeInterval = 60

@Suite("Engine: task management")
struct EngineTaskTests {
    @Test func addListAndNextRun() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0), id: "a"))
        try e.add(task(.weekly, start: date(2026, 5, 6, 9, 0), id: "b"))
        let list = e.list(now: date(2026, 5, 4, 12, 0))
        #expect(list.map(\.task.id) == ["a", "b"])
        #expect(parts(list[0].nextRun!) == [2026, 5, 5, 8, 0])
        #expect(parts(list[1].nextRun!) == [2026, 5, 6, 9, 0])
        #expect(e.task(id: "b")?.recurrence == .weekly)
        #expect(e.task(id: "zzz") == nil)
    }

    @Test func duplicateIDAndValidationAreRejected() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0), id: "a"))
        #expect(throws: ScheduleError.duplicateID("a")) { try e.add(task(.daily, start: date(2026, 5, 4, 8, 0), id: "a")) }
        #expect(throws: ScheduleError.limitOutOfRange(10)) {
            try e.add(task(.daily, start: date(2026, 5, 4, 8, 0), id: "b", action: .setLimit(10)))
        }
        #expect(e.list(now: date(2026, 5, 4)).count == 1)
    }

    @Test func removeAndSetActive() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0), id: "a"))
        try e.setActive(id: "a", active: false)
        #expect(e.task(id: "a")?.active == false)
        #expect(e.list(now: date(2026, 5, 4))[0].nextRun == nil)
        try e.remove(id: "a")
        #expect(e.list(now: date(2026, 5, 4)).isEmpty)
        #expect(throws: ScheduleError.taskNotFound("a")) { try e.remove(id: "a") }
        #expect(throws: ScheduleError.taskNotFound("a")) { try e.setActive(id: "a", active: true) }
    }

    @Test func failingStoreSurfacesErrorsAndDoesNotApplyThrowingChanges() {
        let e = ScheduleEngine(store: FailingStore(), calendar: calendar())
        #expect(throws: ScheduleError.self) { try e.add(task(.daily, start: date(2026, 5, 4, 8, 0))) }
        #expect(e.list(now: date(2026, 5, 4)).isEmpty)
        e.recordRun(ScheduleRun(taskID: "x", action: .topUp, scheduledFor: date(2026, 5, 4), ranAt: date(2026, 5, 4), outcome: "ok", caughtUp: false))
        #expect(e.history().count == 1) // in-memory state stays authoritative
        #expect(e.lastSaveError != nil)
    }
}

@Suite("Engine: due, catch-up and skip")
struct EngineDueTests {
    @Test func notDueBeforeTimeDueAtTimeAndExactlyOnce() throws {
        let e = engine()
        let t = task(.daily, start: date(2026, 5, 4, 8, 0))
        try e.add(t)
        #expect(e.due(now: date(2026, 5, 4, 7, 59), catchUp: false).isEmpty)
        #expect(e.due(now: date(2026, 5, 4, 8, 0), catchUp: false) == [DueTask(task: t, scheduledFor: date(2026, 5, 4, 8, 0), caughtUp: false)])
        #expect(e.due(now: date(2026, 5, 4, 8, 1), catchUp: false).isEmpty)
        #expect(e.due(now: date(2026, 5, 4, 23, 0), catchUp: true).isEmpty)
        #expect(e.due(now: date(2026, 5, 5, 8, 2), catchUp: false).map(\.scheduledFor) == [date(2026, 5, 5, 8, 0)])
        #expect(e.history().isEmpty)
    }

    @Test func toleranceBoundary() throws {
        let start = date(2026, 5, 4, 8, 0)
        let onTime = engine()
        try onTime.add(task(.daily, start: start))
        #expect(onTime.due(now: start.addingTimeInterval(15 * minute), catchUp: false).map(\.caughtUp) == [false])

        let late = engine()
        try late.add(task(.daily, start: start))
        #expect(late.due(now: start.addingTimeInterval(15 * minute + 1), catchUp: false).isEmpty)
        #expect(late.history().map(\.outcome) == [ScheduleRun.skippedMissedOutcome])
    }

    @Test func customTolerance() throws {
        let e = ScheduleEngine(store: MemoryScheduleStore(), calendar: calendar(), missedTolerance: 60)
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0)))
        #expect(e.due(now: date(2026, 5, 4, 8, 2), catchUp: true).map(\.caughtUp) == [true])
    }

    @Test func missedWithoutCatchUpIsSkippedAndLoggedOnce() throws {
        let e = engine()
        let t = task(.daily, start: date(2026, 5, 4, 8, 0), action: .setLimit(80))
        try e.add(t)
        _ = e.due(now: date(2026, 5, 4, 8, 0), catchUp: false)
        // Mac off for three days; wakes at 12:00 on 05-07.
        let now = date(2026, 5, 7, 12, 0)
        #expect(e.due(now: now, catchUp: false).isEmpty)
        #expect(e.history() == [ScheduleRun(taskID: "t1", action: .setLimit(80), scheduledFor: date(2026, 5, 7, 8, 0),
                                            ranAt: now, outcome: "skipped (missed)", caughtUp: false)])
        #expect(e.due(now: now.addingTimeInterval(minute), catchUp: false).isEmpty)
        #expect(e.history().count == 1)
        #expect(e.task(id: "t1")?.active == true)
    }

    @Test func missedWithCatchUpReturnsOnlyMostRecent() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0)))
        _ = e.due(now: date(2026, 5, 4, 8, 0), catchUp: true)
        let due = e.due(now: date(2026, 5, 7, 12, 0), catchUp: true)
        #expect(due.count == 1)
        #expect(due[0].scheduledFor == date(2026, 5, 7, 8, 0))
        #expect(due[0].caughtUp)
        #expect(e.history().isEmpty)
        #expect(e.due(now: date(2026, 5, 7, 12, 1), catchUp: true).isEmpty)
    }

    @Test func onTimeOccurrenceSupersedesOlderMissedOnes() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0)))
        _ = e.due(now: date(2026, 5, 4, 8, 0), catchUp: false)
        // Woken by the wake timer exactly on time after missing two days.
        let due = e.due(now: date(2026, 5, 7, 8, 0, 30), catchUp: false)
        #expect(due.map(\.scheduledFor) == [date(2026, 5, 7, 8, 0)])
        #expect(due.map(\.caughtUp) == [false])
        #expect(e.history().map(\.scheduledFor) == [date(2026, 5, 6, 8, 0)])
        #expect(e.history().map(\.outcome) == ["skipped (missed)"])

        let e2 = engine()
        try e2.add(task(.daily, start: date(2026, 5, 4, 8, 0)))
        _ = e2.due(now: date(2026, 5, 4, 8, 0), catchUp: true)
        #expect(e2.due(now: date(2026, 5, 7, 8, 0, 30), catchUp: true).map(\.caughtUp) == [false])
        #expect(e2.history().isEmpty)
    }

    @Test func multipleTasksSortedByScheduledTime() throws {
        let e = engine()
        let late = task(.daily, start: date(2026, 5, 4, 8, 10), id: "late")
        let early = task(.daily, start: date(2026, 5, 4, 8, 5), id: "early")
        try e.add(late); try e.add(early)
        #expect(e.due(now: date(2026, 5, 4, 8, 12), catchUp: false).map(\.task.id) == ["early", "late"])
    }

    @Test func onceTaskDeactivatesAfterDelivery() throws {
        let e = engine()
        try e.add(task(.once, start: date(2026, 5, 4, 8, 0)))
        let due = e.due(now: date(2026, 5, 4, 8, 3), catchUp: false)
        #expect(due.count == 1)
        #expect(due[0].task.active) // reported as it was when it became due
        #expect(e.task(id: "t1")?.active == false)
        #expect(e.list(now: date(2026, 5, 4, 8, 3))[0].nextRun == nil)
        #expect(e.due(now: date(2026, 5, 5), catchUp: true).isEmpty)
    }

    @Test func missedOnceTaskIsSkippedAndDeactivated() throws {
        let e = engine()
        try e.add(task(.once, start: date(2024, 1, 1, 8, 0)))
        #expect(e.due(now: date(2026, 5, 4, 8, 0), catchUp: false).isEmpty) // > 400 days old, still found
        #expect(e.task(id: "t1")?.active == false)
        #expect(e.history().count == 1)
    }

    @Test func recordRunDoesNotDeactivateOnceTask() throws {
        let e = engine()
        try e.add(task(.once, start: date(2026, 6, 1, 8, 0)))
        e.recordRun(ScheduleRun(taskID: "t1", action: .calibrate, scheduledFor: date(2026, 5, 4), ranAt: date(2026, 5, 4), outcome: "ok", caughtUp: false))
        #expect(e.task(id: "t1")?.active == true)
    }

    @Test func inactiveTasksAreNeverDueAndDoNotBurstWhenReEnabled() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0)))
        try e.setActive(id: "t1", active: false)
        #expect(e.due(now: date(2026, 5, 4, 8, 1), catchUp: true).isEmpty)
        #expect(e.due(now: date(2026, 5, 6, 9, 0), catchUp: true).isEmpty)
        try e.setActive(id: "t1", active: true)
        #expect(e.due(now: date(2026, 5, 6, 9, 1), catchUp: true).isEmpty)
        #expect(e.history().isEmpty)
        #expect(e.due(now: date(2026, 5, 7, 8, 0), catchUp: false).count == 1)
    }

    @Test func setActiveWithNowMarksPastOccurrencesHandled() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 8, 0), active: false))
        try e.setActive(id: "t1", active: true, now: date(2026, 5, 10, 9, 0))
        #expect(e.due(now: date(2026, 5, 10, 9, 0), catchUp: true).isEmpty)
        #expect(e.history().isEmpty)
    }

    @Test func addWithNowIgnoresPastOccurrences() throws {
        let e = engine()
        try e.add(task(.monthly, start: date(2026, 1, 15, 8, 0)), now: date(2026, 5, 20, 12, 0))
        #expect(e.due(now: date(2026, 5, 20, 12, 0), catchUp: true).isEmpty)
        #expect(e.history().isEmpty)
        #expect(parts(e.list(now: date(2026, 5, 20, 12, 0))[0].nextRun!) == [2026, 6, 15, 8, 0])
    }

    @Test func addWithoutNowTreatsPastOccurrencesAsMissed() throws {
        // Documented contract: integrators should pass `now:`; without it a past start produces a missed occurrence.
        let skip = engine()
        try skip.add(task(.daily, start: date(2026, 5, 1, 8, 0)))
        #expect(skip.due(now: date(2026, 5, 4, 12, 0), catchUp: false).isEmpty)
        #expect(skip.history().map(\.scheduledFor) == [date(2026, 5, 4, 8, 0)])
        let run = engine()
        try run.add(task(.daily, start: date(2026, 5, 1, 8, 0)))
        #expect(run.due(now: date(2026, 5, 4, 12, 0), catchUp: true).map(\.caughtUp) == [true])
    }

    @Test func addWithNowKeepsOccurrenceExactlyAtNow() throws {
        let e = engine()
        let now = date(2026, 5, 4, 8, 0)
        try e.add(task(.daily, start: date(2026, 5, 1, 8, 0)), now: now)
        #expect(e.due(now: now, catchUp: false).map(\.scheduledFor) == [now])
    }

    @Test func exactlyOnceAcrossRestart() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileScheduleStore(url: url)
        let e1 = engine(store)
        try e1.add(task(.daily, start: date(2026, 5, 4, 8, 0)))
        #expect(e1.due(now: date(2026, 5, 4, 8, 1), catchUp: false).count == 1)
        let e2 = engine(store)
        #expect(e2.due(now: date(2026, 5, 4, 8, 2), catchUp: true).isEmpty)
        #expect(e2.due(now: date(2026, 5, 5, 8, 1), catchUp: false).count == 1)
    }

    @Test func dueOnDSTGapDay() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 3, 6, 2, 30)))
        _ = e.due(now: date(2026, 3, 7, 2, 31), catchUp: false)
        #expect(e.due(now: date(2026, 3, 8, 3, 29), catchUp: false).isEmpty)
        #expect(e.due(now: date(2026, 3, 8, 3, 31), catchUp: false).map { parts($0.scheduledFor) } == [[2026, 3, 8, 3, 30]])
        #expect(e.due(now: date(2026, 3, 8, 23, 0), catchUp: true).isEmpty)
    }
}

@Suite("Engine: wake and history")
struct EngineWakeHistoryTests {
    @Test func nextWakeDateIsEarliestActiveWakeTask() throws {
        let e = engine()
        try e.add(task(.daily, start: date(2026, 5, 4, 6, 0), id: "noWake", wake: false))
        try e.add(task(.daily, start: date(2026, 5, 4, 7, 0), id: "inactive", active: false))
        try e.add(task(.daily, start: date(2026, 5, 4, 9, 0), id: "wake"))
        try e.add(task(.weekly, start: date(2026, 5, 8, 8, 0), id: "later"))
        #expect(e.nextWakeDate(now: date(2026, 5, 4, 5, 0)) == date(2026, 5, 4, 9, 0))
        #expect(e.nextWakeDate(now: date(2026, 5, 4, 9, 0)) == date(2026, 5, 5, 9, 0)) // strictly after now
        try e.remove(id: "wake")
        #expect(e.nextWakeDate(now: date(2026, 5, 4, 9, 0)) == date(2026, 5, 8, 8, 0))
    }

    @Test func nextWakeDateNilWhenNothingToWakeFor() throws {
        let e = engine()
        #expect(e.nextWakeDate(now: date(2026, 5, 4)) == nil)
        try e.add(task(.once, start: date(2026, 5, 1, 8, 0)))
        #expect(e.nextWakeDate(now: date(2026, 5, 4)) == nil)
    }

    @Test func historyIsBoundedNewestLast() {
        let e = engine(historyLimit: 3)
        for i in 0..<5 {
            e.recordRun(ScheduleRun(taskID: "t\(i)", action: .topUp, scheduledFor: date(2026, 5, 4), ranAt: date(2026, 5, 4), outcome: "ok", caughtUp: false))
        }
        #expect(e.history().map(\.taskID) == ["t2", "t3", "t4"])
        #expect(e.history(limit: 2).map(\.taskID) == ["t3", "t4"])
        #expect(e.history(limit: 0).isEmpty)
    }

    @Test func historyLimitAppliedToLoadedState() {
        let runs = (0..<10).map {
            ScheduleRun(taskID: "t\($0)", action: .pause, scheduledFor: date(2026, 5, 4), ranAt: date(2026, 5, 4), outcome: "ok", caughtUp: false)
        }
        let e = engine(MemoryScheduleStore(ScheduleState(history: runs)), historyLimit: 4)
        #expect(e.history().map(\.taskID) == ["t6", "t7", "t8", "t9"])
    }
}
