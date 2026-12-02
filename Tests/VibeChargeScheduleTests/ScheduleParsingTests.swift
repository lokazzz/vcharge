import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeSchedule

private let now = date(2026, 5, 4, 10, 0, 30) // Monday

private func parse(_ action: String = "calibrate", value: Int? = nil, at: String = "09:00", date: String? = nil,
                   repeat r: String = "daily", days: String? = nil, wake: Bool = true) throws -> ScheduleTask {
    try ScheduleParsing.task(action: action, value: value, at: at, date: date, repeat: r, days: days, wake: wake,
                             now: now, calendar: calendar(), id: "p")
}

@Suite("CLI parsing")
struct ScheduleParsingTests {
    @Test func everyActionName() throws {
        let cases: [(String, Int?, ScheduleAction)] = [
            ("set-limit", 80, .setLimit(80)), ("calibrate", nil, .calibrate), ("topup", nil, .topUp), ("pause", nil, .pause),
            ("discharge", 50, .dischargeTo(50)), ("lpm-on", nil, .lowPowerOn), ("lpm-off", nil, .lowPowerOff),
        ]
        for (name, value, expected) in cases {
            let t = try parse(name, value: value)
            #expect(t.action == expected)
            #expect(t.action.cliName == name)
        }
        #expect(cases.map(\.0) == ScheduleParsing.actionNames)
        #expect(try parse("SET-LIMIT", value: 90).action == .setLimit(90))
    }

    @Test func actionErrors() {
        #expect(throws: ScheduleError.unknownAction("explode")) { try parse("explode") }
        #expect(throws: ScheduleError.missingValue(action: "set-limit")) { try parse("set-limit") }
        #expect(throws: ScheduleError.missingValue(action: "discharge")) { try parse("discharge") }
        #expect(throws: ScheduleError.unexpectedValue(action: "topup")) { try parse("topup", value: 80) }
        #expect(throws: ScheduleError.limitOutOfRange(101)) { try parse("set-limit", value: 101) }
        #expect(throws: ScheduleError.dischargeTargetOutOfRange(5)) { try parse("discharge", value: 5) }
    }

    @Test func timeWithoutDateIsNextAtOrAfterNow() throws {
        let later = try parse(at: "10:30")
        #expect(later.start == date(2026, 5, 4, 10, 30))
        let earlier = try parse(at: "09:00")
        #expect(earlier.start == date(2026, 5, 5, 9, 0))
        let sameMinute = try parse(at: "10:00") // 10:00:00 < now (10:00:30) → tomorrow
        #expect(sameMinute.start == date(2026, 5, 5, 10, 0))
        #expect(try parse(at: "7:05").start == date(2026, 5, 5, 7, 5))
    }

    @Test func timeAtExactlyNowIsToday() throws {
        let exact = date(2026, 5, 4, 10, 0)
        let t = try ScheduleParsing.task(action: "pause", value: nil, at: "10:00", date: nil, repeat: "once", days: nil,
                                         wake: true, now: exact, calendar: calendar())
        #expect(t.start == exact)
    }

    @Test func explicitDate() throws {
        let t = try parse(at: "06:45", date: "2026-07-01", repeat: "monthly", wake: false)
        #expect(t.start == date(2026, 7, 1, 6, 45))
        #expect(t.recurrence == .monthly)
        #expect(t.wake == false)
        #expect(t.active)
        #expect(t.timeZoneID == nil)
        // Past date is fine for a recurring task (it anchors the recurrence).
        #expect(try parse(date: "2026-01-31", repeat: "monthly").start == date(2026, 1, 31, 9, 0))
    }

    @Test func onceInThePastIsRejected() {
        #expect(throws: ScheduleError.startInPast) { try parse(at: "09:00", date: "2026-05-04", repeat: "once") }
        #expect(throws: ScheduleError.startInPast) { try parse(date: "2025-12-31", repeat: "once") }
    }

    @Test func timeErrors() {
        for bad in ["25:00", "12:60", "7:5", "ab:cd", "1200", "12:00:00", "", "-1:00", "１２:００"] {
            #expect(throws: ScheduleError.invalidTime(bad)) { try parse(at: bad) }
        }
    }

    @Test func dateErrors() throws {
        for bad in ["2026-02-30", "2026-13-01", "2026/01/01", "26-01-01", "2026-1-1", "tomorrow", "2027-02-29"] {
            #expect(throws: ScheduleError.invalidDate(bad)) { try parse(date: bad) }
        }
        #expect(try parse(date: "2028-02-29", repeat: "yearly").start == date(2028, 2, 29, 9, 0))
    }

    @Test func repeatValues() throws {
        for r in Recurrence.allCases where r != .once {
            #expect(try parse(repeat: r.rawValue).recurrence == r)
        }
        #expect(try parse(repeat: "Weekly").recurrence == .weekly)
        #expect(throws: ScheduleError.unknownRecurrence("hourly")) { try parse(repeat: "hourly") }
    }

    @Test func days() throws {
        #expect(try parse(repeat: "weekly", days: "mon,wed").weekdays == [2, 4])
        #expect(try parse(repeat: "biweekly", days: "Sun, sat,FRIDAY,sun").weekdays == [1, 6, 7])
        #expect(try parse(repeat: "weekly").weekdays == [])
        #expect(throws: ScheduleError.invalidDays("mon,funday")) { try parse(repeat: "weekly", days: "mon,funday") }
        #expect(throws: ScheduleError.invalidDays("mon,")) { try parse(repeat: "weekly", days: "mon,") }
        #expect(throws: ScheduleError.daysNotApplicable(.daily)) { try parse(repeat: "daily", days: "mon") }
    }

    @Test func parsedWeeklyTaskSchedulesOnRequestedDays() throws {
        // Created Monday 10:00:30 for Wed + Fri at 09:00 → first run Wednesday.
        let t = try parse(repeat: "weekly", days: "wed,fri")
        let first = ScheduleCalculator.nextOccurrence(of: t, after: now, calendar: calendar())!
        #expect(parts(first) == [2026, 5, 6, 9, 0])
    }

    @Test func dstGapTimeOnStartDay() throws {
        let t = try ScheduleParsing.task(action: "calibrate", value: nil, at: "02:30", date: "2026-03-08", repeat: "daily",
                                         days: nil, wake: true, now: date(2026, 3, 1), calendar: calendar())
        #expect(parts(t.start) == [2026, 3, 8, 3, 30])
        // Known limitation: the time of day is derived from `start`, so a recurring task whose first day falls in
        // the gap keeps the shifted wall time (ScheduleTask has no separate wall-clock field).
        let next = ScheduleCalculator.nextOccurrence(of: t, after: t.start, calendar: calendar())!
        #expect(parts(next) == [2026, 3, 9, 3, 30])
    }
}

@Suite("Validation and templates")
struct ValidationTemplateTests {
    private let start = date(2026, 5, 4, 8, 0)

    @Test func limits() throws {
        try ScheduleValidation.validate(task(.daily, start: start, action: .setLimit(20)))
        try ScheduleValidation.validate(task(.daily, start: start, action: .setLimit(100)))
        try ScheduleValidation.validate(task(.daily, start: start, action: .dischargeTo(20)))
        #expect(throws: ScheduleError.limitOutOfRange(19)) { try ScheduleValidation.validate(task(.daily, start: start, action: .setLimit(19))) }
        #expect(throws: ScheduleError.limitOutOfRange(101)) { try ScheduleValidation.validate(task(.daily, start: start, action: .setLimit(101))) }
        #expect(throws: ScheduleError.dischargeTargetOutOfRange(101)) { try ScheduleValidation.validate(task(.daily, start: start, action: .dischargeTo(101))) }
        #expect(throws: ScheduleError.dischargeTargetOutOfRange(0)) { try ScheduleValidation.validate(task(.daily, start: start, action: .dischargeTo(0))) }
    }

    @Test func weekdaysAndOtherFields() throws {
        try ScheduleValidation.validate(task(.weekly, start: start, weekdays: [1, 7]))
        try ScheduleValidation.validate(task(.biweekly, start: start, weekdays: [2]))
        #expect(throws: ScheduleError.invalidWeekday(0)) { try ScheduleValidation.validate(task(.weekly, start: start, weekdays: [0])) }
        #expect(throws: ScheduleError.invalidWeekday(8)) { try ScheduleValidation.validate(task(.weekly, start: start, weekdays: [2, 8])) }
        #expect(throws: ScheduleError.weekdaysNotApplicable(.daily)) { try ScheduleValidation.validate(task(.daily, start: start, weekdays: [2])) }
        #expect(throws: ScheduleError.invalidTimeZone("Mars/Base")) { try ScheduleValidation.validate(task(.daily, start: start, zone: "Mars/Base")) }
        #expect(throws: ScheduleError.emptyID) { try ScheduleValidation.validate(task(.daily, start: start, id: "  ")) }
        try ScheduleValidation.validate(task(.daily, start: start, zone: berlin))
    }

    @Test func errorDescriptionsAreClear() {
        #expect(ScheduleError.limitOutOfRange(5).description == "Charge limit must be between 20 and 100% (got 5).")
        #expect(ScheduleError.invalidWeekday(9).description.contains("1 (Sunday) and 7 (Saturday)"))
        #expect(ScheduleError.unknownAction("x").description.contains("set-limit, calibrate, topup, pause, discharge, lpm-on, lpm-off"))
        #expect(ScheduleError.unknownRecurrence("x").description.contains("once, daily, weekdays, weekly, biweekly, monthly, yearly"))
        #expect(ScheduleError.taskNotFound("abc").description.contains("abc"))
        #expect(ScheduleError.unknownTemplate("x").description.contains("monthly-calibration"))
    }

    @Test func templates() throws {
        let m = ScheduleTemplates.monthlyCalibration(start: start)
        #expect(m.name == "Monthly Calibration")
        #expect(m.action == .calibrate)
        #expect(m.recurrence == .monthly)
        #expect(m.wake && m.active)
        let b = ScheduleTemplates.biweeklyCalibration(start: start)
        #expect(b.name == "Biweekly Calibration")
        #expect(b.recurrence == .biweekly)
        #expect(m.id != b.id)
        try ScheduleValidation.validate(m)
        try ScheduleValidation.validate(b)
        #expect(try ScheduleTemplates.template(named: "biweekly-calibration", start: start, id: "x").name == "Biweekly Calibration")
        #expect(throws: ScheduleError.unknownTemplate("weekly-calibration")) { try ScheduleTemplates.template(named: "weekly-calibration", start: start) }
    }
}
