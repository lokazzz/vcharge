import Foundation
import VibeChargeCore

/// A user-facing notice derived from two consecutive status snapshots (F07, F02, F06, F15).
public struct UserNotice: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case macOSCalibrationStarted, macOSCalibrationEnded, dischargeFinished, calibrationFinished
        case heatProtectionTripped, topUpEnded
    }
    public var kind: Kind
    public var title: String
    public var body: String
    public var id: String { kind.rawValue }
}

public enum StatusEventDetector {
    public static func notices(previous old: StatusSnapshot?, current new: StatusSnapshot) -> [UserNotice] {
        guard let old else {
            // First snapshot: only announce a macOS calibration that is already running.
            return new.macosCalibration.active ? [macOSCalibrationNotice] : []
        }
        var out: [UserNotice] = []
        if !old.macosCalibration.active && new.macosCalibration.active { out.append(macOSCalibrationNotice) }
        if old.macosCalibration.active && !new.macosCalibration.active {
            out.append(UserNotice(kind: .macOSCalibrationEnded, title: "macOS calibration finished",
                                  body: "VibeCharge is back in control of charging. If the next step does not start, reconnect your charging cable."))
        }
        if old.state == .discharging && new.state != .discharging && new.state != .calibration {
            out.append(UserNotice(kind: .dischargeFinished, title: "Discharge finished",
                                  body: "The battery is at \(new.battery.percent)%. Holding at the \(new.limit)% limit."))
        }
        if old.calibrationPhase != nil && new.calibrationPhase == nil && !new.macosCalibration.active {
            out.append(UserNotice(kind: .calibrationFinished, title: "Calibration finished",
                                  body: "Back to your \(new.limit)% limit."))
        }
        if !old.heatProtection.tripped && new.heatProtection.tripped {
            let t = new.battery.temperatureC.map { " (\(Fmt.temperature($0)))" } ?? ""
            out.append(UserNotice(kind: .heatProtectionTripped, title: "Heat protection paused charging",
                                  body: "The battery is above \(new.heatProtection.maxTempC) °C\(t). Charging resumes when it cools down."))
        }
        if old.state == .topup && new.state != .topup {
            out.append(UserNotice(kind: .topUpEnded, title: "Top Up ended", body: "Back to your \(new.limit)% limit."))
        }
        return out
    }

    public static let macOSCalibrationNotice = UserNotice(
        kind: .macOSCalibrationStarted, title: "macOS is forcing a battery calibration",
        body: "macOS is charging to 100% to calibrate the battery. Your limit is locked until it finishes.")
}
