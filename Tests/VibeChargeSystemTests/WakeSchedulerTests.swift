import Foundation
import IOKit
import Testing
@testable import VibeChargeSystem

/// TEST-ONLY in-memory replacement for the IOPM scheduling calls. Nothing reaches IOKit.
private final class FakeIOPM: @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    var events: [ScheduledPowerEvent]
    var calls: [String] = []
    var scheduleResult: IOReturn = kIOReturnSuccess

    init(_ events: [ScheduledPowerEvent] = []) { self.events = events }

    var api: PowerEventSchedulingAPI {
        PowerEventSchedulingAPI(
            schedule: { d, by, t in self.lock.withLock {
                self.calls.append("schedule \(by)")
                if self.scheduleResult == kIOReturnSuccess { self.events.append(ScheduledPowerEvent(date: d, scheduledBy: by, type: t)) }
                return self.scheduleResult
            } },
            cancel: { d, by, t in self.lock.withLock {
                self.calls.append("cancel \(by)")
                let before = self.events.count
                self.events.removeAll { $0 == ScheduledPowerEvent(date: d, scheduledBy: by, type: t) }
                return self.events.count < before ? kIOReturnSuccess : kIOReturnNotFound
            } },
            list: { self.lock.withLock { self.events } })
    }
    var callLog: [String] { lock.withLock { calls } }
    var current: [ScheduledPowerEvent] { lock.withLock { events } }
}

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let foreign = ScheduledPowerEvent(date: t0, scheduledBy: "com.example.other-app", type: "wake")

@Suite("IOKitWakeScheduler (mapping only; IOPM is never called)")
struct WakeSchedulerTests {
    @Test("id ↔ tag")
    func tags() {
        #expect(IOKitWakeScheduler.tag(for: "task-1") == "vibecharge.wake.task-1")
        #expect(IOKitWakeScheduler.id(fromTag: "vibecharge.wake.task-1") == "task-1")
        #expect(IOKitWakeScheduler.id(fromTag: "com.example.other-app") == nil)
    }

    @Test("filters our wake events by tag and type")
    func filter() {
        let ours = ScheduledPowerEvent(date: t0, scheduledBy: "vibecharge.wake.a", type: "wake")
        let poweron = ScheduledPowerEvent(date: t0, scheduledBy: "vibecharge.wake.a", type: "poweron")
        let other = ScheduledPowerEvent(date: t0, scheduledBy: "vibecharge.wake.b", type: "wake")
        #expect(IOKitWakeScheduler.ours([foreign, ours, poweron, other]) == [ours, other])
        #expect(IOKitWakeScheduler.ours([foreign, ours, poweron, other], id: "a") == [ours])
    }

    @Test("parses IOPMCopyScheduledPowerEvents dictionaries")
    func parse() {
        let raw: [[String: Any]] = [["time": t0, "scheduledby": "vibecharge.wake.x", "eventtype": "wake"], ["time": "bad"]]
        #expect(IOKitWakeScheduler.parse(raw) == [ScheduledPowerEvent(date: t0, scheduledBy: "vibecharge.wake.x", type: "wake")])
    }

    @Test("schedule replaces the earlier wake for the same id and leaves others alone")
    func scheduleReplaces() async throws {
        let fake = FakeIOPM([foreign])
        let s = IOKitWakeScheduler(api: fake.api)
        try await s.scheduleWake(id: "a", at: t0)
        try await s.scheduleWake(id: "b", at: t0)
        try await s.scheduleWake(id: "a", at: t0 + 3600)
        #expect(fake.current.contains(foreign))
        #expect(s.scheduledWakes().map(\.id).sorted() == ["a", "b"])
        #expect(s.scheduledWakes().first { $0.id == "a" }?.date == t0 + 3600)
        #expect(fake.callLog == ["schedule vibecharge.wake.a", "schedule vibecharge.wake.b", "cancel vibecharge.wake.a", "schedule vibecharge.wake.a"])
    }

    @Test("scheduling the same time again is a no-op")
    func idempotent() async throws {
        let fake = FakeIOPM()
        let s = IOKitWakeScheduler(api: fake.api)
        try await s.scheduleWake(id: "a", at: t0)
        try await s.scheduleWake(id: "a", at: t0 + 0.4)
        #expect(fake.callLog == ["schedule vibecharge.wake.a"])
    }

    @Test("cancel one / all only touches our events")
    func cancel() async throws {
        let fake = FakeIOPM([foreign])
        let s = IOKitWakeScheduler(api: fake.api)
        try await s.scheduleWake(id: "a", at: t0)
        try await s.scheduleWake(id: "b", at: t0 + 60)
        try await s.cancelWake(id: "a")
        #expect(s.scheduledWakes().map(\.id) == ["b"])
        try await s.cancelAll()
        #expect(fake.current == [foreign])
        try await s.cancelWake(id: "missing") // nothing to cancel: fine
    }

    @Test("IOReturn failures are reported")
    func failure() async {
        let fake = FakeIOPM()
        fake.scheduleResult = kIOReturnNotPrivileged
        let s = IOKitWakeScheduler(api: fake.api)
        await #expect(throws: WakeSchedulingError.ioReturn(operation: "IOPMSchedulePowerEvent", code: kIOReturnNotPrivileged)) {
            try await s.scheduleWake(id: "a", at: t0)
        }
    }

    @Test("reading the real schedule works unprivileged (read-only)")
    func realList() {
        let events = PowerEventSchedulingAPI.live.list()
        #expect(IOKitWakeScheduler.ours(events).allSatisfy { $0.scheduledBy.hasPrefix(IOKitWakeScheduler.tagPrefix) })
    }
}
