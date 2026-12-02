import Foundation
import VibeChargeCore

/// Compact, locale-stable formatting used by the menu bar, popover and dashboard.
public enum Fmt {
    public static let missing = "--"

    public static func percent(_ v: Int?) -> String { v.map { "\($0)%" } ?? missing }

    public static func temperature(_ c: Double?) -> String { c.map { String(format: "%.1f°C", $0) } ?? missing }

    public static func watts(_ w: Double?) -> String {
        guard let w else { return missing }
        let a = abs(w)
        return a >= 10 ? String(format: "%.0f W", w) : String(format: "%.1f W", w)
    }

    public static func volts(_ v: Double?) -> String { v.map { String(format: "%.2f V", $0) } ?? missing }

    public static func amps(_ a: Double?) -> String { a.map { String(format: "%.2f A", $0) } ?? missing }

    public static func milliampHours(_ v: Int?) -> String { v.map { "\($0) mAh" } ?? missing }

    /// "1:05" (hours:minutes).
    public static func duration(minutes: Int?) -> String {
        guard let m = minutes, m >= 0 else { return missing }
        return String(format: "%d:%02d", m / 60, m % 60)
    }

    /// "2h 05m", "12m", "45s" for countdowns.
    public static func countdown(seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600, m = (s % 3600) / 60
        if h > 0 { return String(format: "%dh %02dm", h, m) }
        if m > 0 { return "\(m)m" }
        return "\(s)s"
    }

    public static func uptime(seconds: Int) -> String {
        let d = seconds / 86_400, h = (seconds % 86_400) / 3600, m = (seconds % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}

public extension ChargeState {
    /// Human-readable state name shown in the UI.
    var title: String {
        switch self {
        case .charging: "Charging"
        case .pause: "Paused"
        case .sailing: "Sailing"
        case .discharging: "Discharging"
        case .topup: "Top Up"
        case .heatProtect: "Heat Protection"
        case .calibration: "Calibrating"
        case .macosCalibration: "macOS Calibration"
        case .unplugged: "On Battery"
        case .exit: "Inactive"
        }
    }
}

public extension CalibrationPhase {
    var step: Int {
        switch self {
        case .chargeToFull: 1
        case .dischargeTo10: 2
        case .chargeToFullAgain: 3
        }
    }
    var title: String {
        switch self {
        case .chargeToFull: "Charging to 100%"
        case .dischargeTo10: "Discharging to \(CalibrationPhase.dischargeTarget)%"
        case .chargeToFullAgain: "Charging to 100% again"
        }
    }
}

public extension StatusSnapshot {
    /// Signed battery power in watts (positive = charging), from the power flow or V × A.
    var batteryPowerW: Double? {
        if let p = power?.batteryW { return p }
        if let v = battery.voltageV, let a = battery.currentA { return v * a }
        return nil
    }

    /// Lowest level of the sailing range, when sailing is on.
    var sailingLowerBound: Int? { sailing.enabled ? sailing.lower : nil }
}
