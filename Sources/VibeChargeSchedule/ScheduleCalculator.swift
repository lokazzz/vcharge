import Foundation
import VibeChargeCore

/// Pure recurrence arithmetic for `ScheduleTask` (F08).
///
/// Rules:
/// - Every occurrence is derived from the wall-clock time of day of `start` (hour, minute, second) on a
///   candidate local date. Occurrences are never chained from each other, so month-end clamping and DST shifts
///   never accumulate drift.
/// - Wall-clock times are interpreted in `task.timeZoneID` if set and valid, otherwise in the calendar's zone.
///   A Gregorian calendar is always used (so "monthly" and "yearly" mean the same everywhere); the passed
///   calendar contributes its time zone and `firstWeekday` (the latter only matters for biweekly parity).
/// - DST: when the time of day does not exist on a date (spring-forward gap, e.g. 02:30 in New York on the
///   second Sunday of March), the occurrence moves forward by the length of the gap (02:30 → 03:30 local),
///   so the day still gets exactly one occurrence. When the time of day exists twice (fall-back), the first
///   instance (the earlier, daylight-time one) is used — again exactly one occurrence.
/// - Occurrences are never before `start` (fractional seconds of `start` are ignored).
/// - Weekdays use Calendar numbering: 1 = Sunday … 7 = Saturday.
public enum ScheduleCalculator {
    /// Upper bound on day-by-day iteration without a match before giving up (guards against invalid weekday sets).
    static let maxEmptyDays = 400
    /// Safety cap on month/year iteration.
    static let maxPeriods = 100_000

    /// The first occurrence strictly after `date`, or nil if there is none (a past one-time task).
    public static func nextOccurrence(of task: ScheduleTask, after date: Date, calendar: Calendar = .current) -> Date? {
        var result: Date?
        enumerate(task, from: date, calendar: calendar) { occ in
            if occ > date { result = occ; return false }
            return true
        }
        return result
    }

    /// All occurrences `o` with `lower <= o <= upper`, ascending, at most `limit` of them.
    public static func occurrences(of task: ScheduleTask, between lower: Date, and upper: Date,
                                   calendar: Calendar = .current, limit: Int = 10_000) -> [Date] {
        guard lower <= upper, limit > 0 else { return [] }
        var out: [Date] = []
        enumerate(task, from: lower, calendar: calendar) { occ in
            if occ > upper { return false }
            if occ >= lower { out.append(occ) }
            return out.count < limit
        }
        return out
    }

    /// The Gregorian calendar used to interpret `task`: the task's time zone (or the calendar's), and the
    /// calendar's first weekday.
    public static func effectiveCalendar(for task: ScheduleTask, calendar: Calendar) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = task.timeZoneID.flatMap(TimeZone.init(identifier:)) ?? calendar.timeZone
        cal.firstWeekday = calendar.firstWeekday
        cal.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        return cal
    }

    // MARK: - Generation

    /// Calls `body` with occurrences in ascending order, starting at or shortly before `from` (never before
    /// `start`), until `body` returns false or the recurrence is exhausted.
    static func enumerate(_ task: ScheduleTask, from: Date, calendar: Calendar, _ body: (Date) -> Bool) {
        let rule = Rule(task: task, calendar: calendar)
        let lower = max(from, rule.start)
        // Begin one day before `lower`'s local date: a DST shift can move an occurrence across midnight.
        let lowerParts = rule.cal.dateComponents([.year, .month, .day], from: lower)
        guard let ly = lowerParts.year, let lm = lowerParts.month, let ld = lowerParts.day else { return }

        switch task.recurrence {
        case .once:
            _ = body(rule.start)

        case .daily, .weekdays, .weekly, .biweekly:
            guard let lowerNoon = rule.noon(ly, lm, ld),
                  var anchor = rule.cal.date(byAdding: .day, value: -1, to: lowerNoon),
                  let startNoon = rule.noon(rule.sy, rule.sm, rule.sd),
                  var dayOffset = rule.cal.dateComponents([.day], from: startNoon, to: anchor).day
            else { return }
            var emptyDays = 0
            while emptyDays < maxEmptyDays {
                let parts = rule.cal.dateComponents([.year, .month, .day, .weekday], from: anchor)
                if let y = parts.year, let m = parts.month, let d = parts.day, let wd = parts.weekday,
                   rule.matches(weekday: wd, dayOffset: dayOffset),
                   let occ = rule.occurrence(y, m, d), occ >= rule.start {
                    emptyDays = 0
                    if !body(occ) { return }
                } else {
                    emptyDays += 1
                }
                guard let next = rule.cal.date(byAdding: .day, value: 1, to: anchor) else { return }
                anchor = next
                dayOffset += 1
            }

        case .monthly:
            // Month index counted from year 0 to keep the arithmetic trivial.
            var index = ly * 12 + (lm - 1) - 1
            for _ in 0..<maxPeriods {
                let y = index / 12, m = index % 12 + 1
                if let occ = rule.clampedOccurrence(y, m, rule.sd), occ >= rule.start {
                    if !body(occ) { return }
                }
                index += 1
            }

        case .yearly:
            var y = ly - 1
            for _ in 0..<maxPeriods {
                if let occ = rule.clampedOccurrence(y, rule.sm, rule.sd), occ >= rule.start {
                    if !body(occ) { return }
                }
                y += 1
            }
        }
    }

    /// Precomputed pieces of a task's recurrence.
    struct Rule {
        let cal: Calendar
        let start: Date
        let recurrence: Recurrence
        let sy: Int, sm: Int, sd: Int
        let hour: Int, minute: Int, second: Int
        let weekdays: Set<Int>
        /// Offset (days) from `start`'s day back to the first day of its week.
        let startWeekShift: Int

        init(task: ScheduleTask, calendar: Calendar) {
            let cal = ScheduleCalculator.effectiveCalendar(for: task, calendar: calendar)
            self.cal = cal
            self.start = Date(timeIntervalSinceReferenceDate: task.start.timeIntervalSinceReferenceDate.rounded(.down))
            self.recurrence = task.recurrence
            let p = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: start)
            sy = p.year ?? 2000; sm = p.month ?? 1; sd = p.day ?? 1
            hour = p.hour ?? 0; minute = p.minute ?? 0; second = p.second ?? 0
            let startWeekday = p.weekday ?? 1
            switch task.recurrence {
            case .weekly, .biweekly:
                let valid = Set(task.weekdays.filter { (1...7).contains($0) })
                weekdays = valid.isEmpty ? [startWeekday] : valid
            case .weekdays:
                weekdays = [2, 3, 4, 5, 6]
            default:
                weekdays = Set(1...7)
            }
            startWeekShift = (startWeekday - cal.firstWeekday + 7) % 7
        }

        func matches(weekday: Int, dayOffset: Int) -> Bool {
            guard weekdays.contains(weekday) else { return false }
            guard recurrence == .biweekly else { return true }
            // Day offset of this day from the first day of start's week; week index = that / 7 (floored).
            let fromWeekStart = dayOffset + startWeekShift
            let week = fromWeekStart >= 0 ? fromWeekStart / 7 : -((-fromWeekStart + 6) / 7)
            return week % 2 == 0
        }

        func noon(_ y: Int, _ m: Int, _ d: Int) -> Date? {
            cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
        }

        /// The occurrence on local date y-m-d. `Calendar.date(from:)` resolves a non-existent wall time by moving
        /// forward by the DST gap and an ambiguous one to its first instance.
        func occurrence(_ y: Int, _ m: Int, _ d: Int) -> Date? {
            cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: minute, second: second))
        }

        /// Like `occurrence`, but a day beyond the end of the month becomes the month's last day
        /// (Jan 31 → Feb 28/29, Feb 29 → Feb 28 in non-leap years).
        func clampedOccurrence(_ y: Int, _ m: Int, _ d: Int) -> Date? {
            guard let first = noon(y, m, 1), let days = cal.range(of: .day, in: .month, for: first) else { return nil }
            return occurrence(y, m, min(d, days.count))
        }
    }
}
