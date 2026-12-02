import Foundation
import VibeChargeCore

/// Errors raised by schedule validation, parsing, the engine and stores.
public enum ScheduleError: Error, Equatable, Sendable, CustomStringConvertible {
    // Validation
    case emptyID
    case limitOutOfRange(Int)
    case dischargeTargetOutOfRange(Int)
    case invalidWeekday(Int)
    case weekdaysNotApplicable(Recurrence)
    case invalidTimeZone(String)
    // Engine
    case duplicateID(String)
    case taskNotFound(String)
    case persistence(String)
    // Parsing
    case unknownAction(String)
    case missingValue(action: String)
    case unexpectedValue(action: String)
    case invalidTime(String)
    case invalidDate(String)
    case unknownRecurrence(String)
    case invalidDays(String)
    case daysNotApplicable(Recurrence)
    case startInPast
    case unknownTemplate(String)

    public var description: String {
        switch self {
        case .emptyID:
            "Task ID must not be empty."
        case .limitOutOfRange(let v):
            "Charge limit must be between \(ScheduleValidation.limitRange.lowerBound) and \(ScheduleValidation.limitRange.upperBound)% (got \(v))."
        case .dischargeTargetOutOfRange(let v):
            "Discharge target must be between \(ScheduleValidation.dischargeRange.lowerBound) and \(ScheduleValidation.dischargeRange.upperBound)% (got \(v))."
        case .invalidWeekday(let v):
            "Weekday must be between 1 (Sunday) and 7 (Saturday) (got \(v))."
        case .weekdaysNotApplicable(let r):
            "Weekdays can only be set for weekly or biweekly tasks (this task repeats \(r.rawValue))."
        case .invalidTimeZone(let id):
            "Unknown time zone '\(id)'."
        case .duplicateID(let id):
            "A task with ID '\(id)' already exists."
        case .taskNotFound(let id):
            "No scheduled task with ID '\(id)'."
        case .persistence(let msg):
            "Could not save the schedule: \(msg)"
        case .unknownAction(let a):
            "Unknown action '\(a)'. Use one of: \(ScheduleParsing.actionNames.joined(separator: ", "))."
        case .missingValue(let a):
            "Action '\(a)' requires --value N (20-100)."
        case .unexpectedValue(let a):
            "Action '\(a)' does not take a value."
        case .invalidTime(let t):
            "Invalid time '\(t)'. Use HH:MM (24-hour), e.g. 07:30."
        case .invalidDate(let d):
            "Invalid date '\(d)'. Use YYYY-MM-DD, e.g. 2026-01-31."
        case .unknownRecurrence(let r):
            "Unknown repeat '\(r)'. Use one of: \(Recurrence.allCases.map(\.rawValue).joined(separator: ", "))."
        case .invalidDays(let d):
            "Invalid days '\(d)'. Use a comma-separated list of mon, tue, wed, thu, fri, sat, sun."
        case .daysNotApplicable(let r):
            "--days can only be used with --repeat weekly or biweekly (got \(r.rawValue))."
        case .startInPast:
            "The date and time of a one-time task must be in the future."
        case .unknownTemplate(let t):
            "Unknown template '\(t)'. Use one of: \(ScheduleTemplates.names.joined(separator: ", "))."
        }
    }
}
