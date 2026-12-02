import Foundation
import VibeChargeCore

/// Checks a `ScheduleTask` for values the daemon cannot act on.
public enum ScheduleValidation {
    public static let limitRange = 20...100
    public static let dischargeRange = 20...100
    public static let weekdayRange = 1...7

    public static func validate(_ task: ScheduleTask) throws {
        if task.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ScheduleError.emptyID }
        switch task.action {
        case .setLimit(let v) where !limitRange.contains(v):
            throw ScheduleError.limitOutOfRange(v)
        case .dischargeTo(let v) where !dischargeRange.contains(v):
            throw ScheduleError.dischargeTargetOutOfRange(v)
        default:
            break
        }
        if let bad = task.weekdays.first(where: { !weekdayRange.contains($0) }) {
            throw ScheduleError.invalidWeekday(bad)
        }
        if !task.weekdays.isEmpty && task.recurrence != .weekly && task.recurrence != .biweekly {
            throw ScheduleError.weekdaysNotApplicable(task.recurrence)
        }
        if let tz = task.timeZoneID, TimeZone(identifier: tz) == nil {
            throw ScheduleError.invalidTimeZone(tz)
        }
    }
}
