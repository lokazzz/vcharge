import Foundation
import Testing
import VibeChargeCore
import VibeChargeSchedule
@testable import VibeChargeDaemonKit

private final class TestClock: @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date) { self.t = t }
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t += s } }
}

private actor FakeWake: WakeScheduling {
    var wakes: [String: Date] = [:]
    var calls = 0
    func scheduleWake(id: String, at date: Date) { calls += 1; wakes[id] = date }
    func cancelWake(id: String) { calls += 1; wakes[id] = nil }
    func cancelAll() { wakes = [:] }
}

private let admin = CallerInfo(uid: 501, userName: "tester", isAdmin: true)
private let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
private let t0 = Date(timeIntervalSince1970: 1_800_000_000) // fixed reference time

private func make(catchUp: Bool = false) async -> (DaemonService, InProcessClient, TestClock, FakeWake, ScheduleEngine) {
    let clock = TestClock(t0)
    let hw = SimulatedHardware()
    await hw.set(percent: 70)
    var settings = Settings()
    settings.scheduleCatchUp = catchUp
    let engine = ScheduleEngine(store: MemoryScheduleStore(), calendar: utc)
    let wake = FakeWake()
    let svc = DaemonService(hardware: hw, store: MemorySettingsStore(settings),
                            services: DaemonServices(wake: wake, schedule: engine), clock: { clock.now })
    return (svc, InProcessClient(service: svc, caller: admin), clock, wake, engine)
}

@Suite("Scheduler in the daemon (F08)")
struct ScheduleIntegrationTests {
    @Test func dueTaskRunsOnceAndIsRecorded() async throws {
        let (svc, c, clock, _, _) = await make()
        let task = ScheduleTask(id: "t1", action: .setLimit(60), start: t0 + 120, recurrence: .daily)
        _ = try await c.send(.scheduleAdd(task))
        clock.advance(130)
        await svc.tick(); await svc.tick()
        #expect(try await c.send(.configGet(key: "limit")) == .value(ConfigEntry(SettingsCatalogue.descriptor("limit")!, settings: { var s = Settings(); s.limit = 60; return s }())))
        guard case .scheduleHistory(let runs) = try await c.send(.scheduleHistory(limit: 10)) else { Issue.record("no history"); return }
        #expect(runs.count == 1 && runs[0].outcome == "ok" && runs[0].caughtUp == false)
    }

    @Test func missedTaskSkippedWithoutCatchUp() async throws {
        let (svc, c, clock, _, _) = await make(catchUp: false)
        _ = try await c.send(.scheduleAdd(ScheduleTask(id: "t1", action: .setLimit(60), start: t0 + 60, recurrence: .daily)))
        clock.advance(3600) // asleep past the 15-minute tolerance
        await svc.tick()
        guard case .scheduleHistory(let runs) = try await c.send(.scheduleHistory(limit: 10)) else { return }
        #expect(runs.map(\.outcome) == [ScheduleRun.skippedMissedOutcome])
        guard case .value(let limit) = try await c.send(.configGet(key: "limit")) else { return }
        #expect(limit.value == .int(80))
    }

    @Test func missedTaskCaughtUpWhenEnabled() async throws {
        let (svc, c, clock, _, _) = await make(catchUp: true)
        _ = try await c.send(.scheduleAdd(ScheduleTask(id: "t1", action: .setLimit(60), start: t0 + 60, recurrence: .daily)))
        clock.advance(3600)
        await svc.tick()
        guard case .scheduleHistory(let runs) = try await c.send(.scheduleHistory(limit: 10)) else { return }
        #expect(runs.count == 1 && runs[0].caughtUp && runs[0].outcome == "ok")
    }

    @Test func failingActionRecordsReason() async throws {
        let (svc, c, clock, _, _) = await make()
        // Discharge to a level above the current 70% is a precondition failure.
        _ = try await c.send(.scheduleAdd(ScheduleTask(id: "t1", action: .dischargeTo(90), start: t0 + 60, recurrence: .once)))
        clock.advance(61)
        await svc.tick()
        guard case .scheduleHistory(let runs) = try await c.send(.scheduleHistory(limit: 10)) else { return }
        #expect(runs.count == 1 && runs[0].outcome != "ok")
    }

    @Test func wakeTimerTracksNextTask() async throws {
        let (_, c, _, wake, _) = await make()
        _ = try await c.send(.scheduleAdd(ScheduleTask(id: "a", action: .calibrate, start: t0 + 7200, recurrence: .monthly, wake: true)))
        _ = try await c.send(.scheduleAdd(ScheduleTask(id: "b", action: .topUp, start: t0 + 3600, recurrence: .once, wake: false)))
        #expect(await wake.wakes["next-scheduled-task"] == t0 + 7200 - 60)
        _ = try await c.send(.scheduleSetActive(id: "a", active: false))
        #expect(await wake.wakes["next-scheduled-task"] == nil)
    }

    @Test func runNowAndUnknownIDs() async throws {
        let (_, c, _, _, _) = await make()
        _ = try await c.send(.scheduleAdd(ScheduleTask(id: "t1", action: .setLimit(65), start: t0 + 86400, recurrence: .weekly)))
        #expect(try await c.send(.scheduleRun(id: "t1")) == .ok(message: "ran set-limit"))
        guard case .failure(let f) = try await c.send(.scheduleRemove(id: "nope")) else { Issue.record("expected failure"); return }
        #expect(f.code == .usage)
    }

    @Test func invalidTaskIsUsageError() async throws {
        let (_, c, _, _, _) = await make()
        guard case .failure(let f) = try await c.send(.scheduleAdd(ScheduleTask(action: .setLimit(5), start: t0 + 60, recurrence: .daily))) else {
            Issue.record("expected failure"); return
        }
        #expect(f.code == .usage)
    }

    @Test func standardUserCannotSchedule() async throws {
        let (svc, _, _, _, _) = await make()
        let guest = InProcessClient(service: svc, caller: CallerInfo(uid: 502, userName: "guest", isAdmin: false))
        guard case .failure(let f) = try await guest.send(.scheduleAdd(ScheduleTask(action: .topUp, start: t0 + 60, recurrence: .once))) else { return }
        #expect(f.code == .permissionDenied)
        guard case .schedule = try await guest.send(.scheduleList) else { Issue.record("list should be readable"); return }
    }
}
