import Foundation
import VibeChargeCore

/// Builds a `ScheduleTask` from `vcharge schedule add` arguments (PID §6.2):
///
///     vcharge schedule add --action <set-limit|calibrate|topup|pause|discharge|lpm-on|lpm-off> \
///                          [--value N] --at <HH:MM> [--date YYYY-MM-DD] \
///                          --repeat <once|daily|weekdays|weekly|biweekly|monthly|yearly> [--days mon,wed]
public enum ScheduleParsing {
    /// Action names in CLI order.
    public static let actionNames = ["set-limit", "calibrate", "topup", "pause", "discharge", "lpm-on", "lpm-off"]

    private static let dayNames: [String: Int] = [
        "sun": 1, "sunday": 1, "mon": 2, "monday": 2, "tue": 3, "tues": 3, "tuesday": 3,
        "wed": 4, "wednesday": 4, "thu": 5, "thur": 5, "thurs": 5, "thursday": 5,
        "fri": 6, "friday": 6, "sat": 7, "saturday": 7,
    ]

    /// - Parameters:
    ///   - date: First day (local). If nil, the first occurrence is the next `at` time at or after `now`.
    ///   - days: For weekly/biweekly only; empty means the weekday of the first day.
    ///   - calendar: Supplies the time zone (and first weekday). The task's `timeZoneID` is left nil so it follows
    ///     the system time zone.
    /// - Returns: A validated task; `start` has whole seconds.
    public static func task(action: String, value: Int?, at time: String, date: String?, repeat repeatValue: String,
                            days: String?, wake: Bool, now: Date, calendar: Calendar = .current,
                            id: String = UUID().uuidString, name: String? = nil) throws -> ScheduleTask {
        let parsedAction = try self.action(action, value: value)
        guard let recurrence = Recurrence(rawValue: repeatValue.trimmingCharacters(in: .whitespaces).lowercased()) else {
            throw ScheduleError.unknownRecurrence(repeatValue)
        }
        let (hour, minute) = try self.time(time)

        var weekdays: [Int] = []
        if let days, !days.trimmingCharacters(in: .whitespaces).isEmpty {
            guard recurrence == .weekly || recurrence == .biweekly else { throw ScheduleError.daysNotApplicable(recurrence) }
            weekdays = try self.weekdays(days)
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = calendar.timeZone
        cal.firstWeekday = calendar.firstWeekday

        let start: Date
        if let date {
            let (y, m, d) = try self.date(date, calendar: cal)
            guard let s = cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: minute, second: 0)) else {
                throw ScheduleError.invalidDate(date)
            }
            start = s
            if recurrence == .once && start < now { throw ScheduleError.startInPast }
        } else {
            let today = cal.dateComponents([.year, .month, .day], from: now)
            guard let todayAt = cal.date(from: DateComponents(year: today.year, month: today.month, day: today.day,
                                                              hour: hour, minute: minute, second: 0)) else {
                throw ScheduleError.invalidTime(time)
            }
            if todayAt >= now {
                start = todayAt
            } else {
                guard let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) else { throw ScheduleError.invalidTime(time) }
                let t = cal.dateComponents([.year, .month, .day], from: tomorrow)
                guard let s = cal.date(from: DateComponents(year: t.year, month: t.month, day: t.day, hour: hour, minute: minute, second: 0)) else {
                    throw ScheduleError.invalidTime(time)
                }
                start = s
            }
        }

        let task = ScheduleTask(id: id, name: name, action: parsedAction, start: start, recurrence: recurrence,
                                weekdays: weekdays, active: true, wake: wake, timeZoneID: nil)
        try ScheduleValidation.validate(task)
        return task
    }

    /// Maps a CLI action name (and `--value`) to a `ScheduleAction`.
    public static func action(_ name: String, value: Int?) throws -> ScheduleAction {
        let key = name.trimmingCharacters(in: .whitespaces).lowercased()
        let needsValue = key == "set-limit" || key == "discharge"
        guard actionNames.contains(key) else { throw ScheduleError.unknownAction(name) }
        if needsValue && value == nil { throw ScheduleError.missingValue(action: key) }
        if !needsValue && value != nil { throw ScheduleError.unexpectedValue(action: key) }
        switch key {
        case "set-limit":
            guard let value, ScheduleValidation.limitRange.contains(value) else { throw ScheduleError.limitOutOfRange(value ?? 0) }
            return .setLimit(value)
        case "discharge":
            guard let value, ScheduleValidation.dischargeRange.contains(value) else { throw ScheduleError.dischargeTargetOutOfRange(value ?? 0) }
            return .dischargeTo(value)
        case "calibrate": return .calibrate
        case "topup": return .topUp
        case "pause": return .pause
        case "lpm-on": return .lowPowerOn
        default: return .lowPowerOff
        }
    }

    /// Parses "HH:MM" (24-hour; a single-digit hour is accepted).
    public static func time(_ text: String) throws -> (hour: Int, minute: Int) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let h = Int(parts[0]), let m = Int(parts[1]), (0...23).contains(h), (0...59).contains(m) else {
            throw ScheduleError.invalidTime(text)
        }
        return (h, m)
    }

    /// Parses "YYYY-MM-DD" and rejects dates that do not exist (e.g. 2026-02-30).
    public static func date(_ text: String, calendar: Calendar) throws -> (year: Int, month: Int, day: Int) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else {
            throw ScheduleError.invalidDate(text)
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = calendar.timeZone
        guard let noon = cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12)) else { throw ScheduleError.invalidDate(text) }
        let back = cal.dateComponents([.year, .month, .day], from: noon)
        guard back.year == y, back.month == m, back.day == d else { throw ScheduleError.invalidDate(text) }
        return (y, m, d)
    }

    /// Parses "mon,wed" into sorted, de-duplicated Calendar weekdays (1 = Sunday … 7 = Saturday).
    public static func weekdays(_ text: String) throws -> [Int] {
        var result = Set<Int>()
        for raw in text.split(separator: ",", omittingEmptySubsequences: false) {
            let key = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard let wd = dayNames[key] else { throw ScheduleError.invalidDays(text) }
            result.insert(wd)
        }
        guard !result.isEmpty else { throw ScheduleError.invalidDays(text) }
        return result.sorted()
    }
}
