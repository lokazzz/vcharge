import Foundation
import VibeChargeCore

/// Ready-made tasks offered by the UI and `vcharge schedule template` (F08).
public enum ScheduleTemplates {
    /// CLI names, as in `vcharge schedule template <name>`.
    public static let names = ["monthly-calibration", "biweekly-calibration"]

    public static func monthlyCalibration(start: Date, id: String = UUID().uuidString, wake: Bool = true) -> ScheduleTask {
        ScheduleTask(id: id, name: "Monthly Calibration", action: .calibrate, start: start, recurrence: .monthly, wake: wake)
    }

    public static func biweeklyCalibration(start: Date, id: String = UUID().uuidString, wake: Bool = true) -> ScheduleTask {
        ScheduleTask(id: id, name: "Biweekly Calibration", action: .calibrate, start: start, recurrence: .biweekly, wake: wake)
    }

    /// Looks a template up by its CLI name.
    public static func template(named name: String, start: Date, id: String = UUID().uuidString, wake: Bool = true) throws -> ScheduleTask {
        switch name.lowercased() {
        case "monthly-calibration": monthlyCalibration(start: start, id: id, wake: wake)
        case "biweekly-calibration": biweeklyCalibration(start: start, id: id, wake: wake)
        default: throw ScheduleError.unknownTemplate(name)
        }
    }
}
