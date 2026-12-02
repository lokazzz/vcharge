import Foundation
import VibeChargeCore
@testable import VibeChargeSchedule

let newYork = "America/New_York"
let berlin = "Europe/Berlin"

/// A Gregorian calendar in `zone` with an explicit first weekday (1 = Sunday, 2 = Monday).
func calendar(_ zone: String = newYork, firstWeekday: Int = 2) -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: zone)!
    cal.firstWeekday = firstWeekday
    return cal
}

/// Local wall-clock date in `zone`.
func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0, zone: String = newYork) -> Date {
    calendar(zone).date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi, second: s))!
}

/// Local (y, m, d, h, mi) of `date` in `zone`.
func parts(_ date: Date, zone: String = newYork) -> [Int] {
    let c = calendar(zone).dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return [c.year!, c.month!, c.day!, c.hour!, c.minute!]
}

func task(_ recurrence: Recurrence, start: Date, weekdays: [Int] = [], id: String = "t1",
          action: ScheduleAction = .calibrate, active: Bool = true, wake: Bool = true, zone: String? = nil) -> ScheduleTask {
    ScheduleTask(id: id, name: nil, action: action, start: start, recurrence: recurrence, weekdays: weekdays,
                 active: active, wake: wake, timeZoneID: zone)
}

/// The first `count` occurrences at or after the task's start, as local [y, m, d, h, mi].
func firstOccurrences(_ t: ScheduleTask, _ count: Int, cal: Calendar = calendar(), zone: String = newYork) -> [[Int]] {
    var out: [[Int]] = []
    var cursor = t.start.addingTimeInterval(-1)
    while out.count < count, let next = ScheduleCalculator.nextOccurrence(of: t, after: cursor, calendar: cal) {
        out.append(parts(next, zone: zone))
        cursor = next
    }
    return out
}

func tempURL(_ name: String = "schedule.json") -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("vc-schedule-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent(name)
}

/// Store whose saves always fail.
struct FailingStore: ScheduleStore {
    struct Failure: Error {}
    func load() -> ScheduleState { ScheduleState() }
    func save(_ state: ScheduleState) throws { throw Failure() }
}
