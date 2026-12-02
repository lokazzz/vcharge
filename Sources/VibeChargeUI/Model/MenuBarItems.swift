import Foundation
import VibeChargeCore

/// Menu bar item catalog (PID F22). Raw values are the IDs stored in `ui.menubar.items`.
public enum MenuBarItem: String, CaseIterable, Sendable, Identifiable, Hashable {
    // Battery Health
    case maxCapacity = "health.max-capacity"
    case macOSCapacity = "health.macos-capacity"
    case condition = "health.condition"
    case cycles = "health.cycles"
    // Battery Specs
    case hardwarePercent = "battery.hardware-percent"
    case temperature = "battery.temperature"
    case time = "battery.time"
    case current = "battery.current"
    case voltage = "battery.voltage"
    case power = "battery.power"
    case systemLoad = "battery.system-load"
    // Adapter
    case adapterCurrent = "adapter.current"
    case adapterVoltage = "adapter.voltage"
    case adapterPower = "adapter.power"
    // Status
    case calibration = "status.calibration"
    case heatProtection = "status.heat-protection"
    case sailing = "status.sailing"
    case topUp = "status.top-up"

    public var id: String { rawValue }

    public enum Group: String, CaseIterable, Sendable, Identifiable {
        case health = "Battery Health", specs = "Battery Specs", adapter = "Adapter", status = "Status"
        public var id: String { rawValue }
        public var items: [MenuBarItem] { MenuBarItem.allCases.filter { $0.group == self } }
    }

    public var group: Group {
        switch self {
        case .maxCapacity, .macOSCapacity, .condition, .cycles: .health
        case .hardwarePercent, .temperature, .time, .current, .voltage, .power, .systemLoad: .specs
        case .adapterCurrent, .adapterVoltage, .adapterPower: .adapter
        case .calibration, .heatProtection, .sailing, .topUp: .status
        }
    }

    public var title: String {
        switch self {
        case .maxCapacity: "Max Capacity"
        case .macOSCapacity: "macOS Capacity"
        case .condition: "Condition"
        case .cycles: "Cycles"
        case .hardwarePercent: "Hardware %"
        case .temperature: "Temperature"
        case .time: "Time to Full/Remaining"
        case .current: "Current"
        case .voltage: "Voltage"
        case .power: "Power"
        case .systemLoad: "System Load"
        case .adapterCurrent: "Adapter Current"
        case .adapterVoltage: "Adapter Voltage"
        case .adapterPower: "Adapter Power"
        case .calibration: "Calibration"
        case .heatProtection: "Heat Protection"
        case .sailing: "Sailing"
        case .topUp: "Top Up"
        }
    }

    /// Compact text for the menu bar. Status items return nil (hidden) unless their mode is active;
    /// values the daemon does not report render as "--".
    public func text(for s: StatusSnapshot) -> String? {
        switch self {
        case .maxCapacity: return s.health.maxCapacityPct.map { "♥\($0)%" } ?? "♥\(Fmt.missing)"
        case .macOSCapacity: return Fmt.milliampHours(s.fullChargeCapacitymAh)
        case .condition: return Fmt.missing  // not in StatusSnapshot yet (Core change request)
        case .cycles: return s.health.cycles.map { "\($0) cyc" } ?? "\(Fmt.missing) cyc"
        case .hardwarePercent: return "HW \(Fmt.percent(s.battery.hardwarePercent))"
        case .temperature: return Fmt.temperature(s.battery.temperatureC)
        case .time: return Fmt.duration(minutes: s.battery.timeRemainingMin)
        case .current: return Fmt.amps(s.battery.currentA)
        case .voltage: return Fmt.volts(s.battery.voltageV)
        case .power: return Fmt.watts(s.batteryPowerW)
        case .systemLoad: return Fmt.watts(s.power?.systemLoadW)
        case .adapterCurrent: return Fmt.missing   // adapter V/A not in StatusSnapshot yet (Core change request)
        case .adapterVoltage: return Fmt.missing
        case .adapterPower: return s.adapter.connected ? Fmt.watts(s.adapter.drawW) : Fmt.watts(0)
        case .calibration:
            if s.macosCalibration.active { return "macOS Cal" }
            return s.calibrationPhase.map { "Cal \($0.step)/3" }
        case .heatProtection: return s.heatProtection.tripped || s.state == .heatProtect ? "Heat" : nil
        case .sailing: return s.state == .sailing ? "Sail" : nil
        case .topUp: return s.state == .topup ? "Top Up" : nil
        }
    }
}

/// Everything the menu bar label shows, computed without SwiftUI so it can be unit-tested (PID F18/F22).
public struct MenuBarLabelModel: Equatable, Sendable {
    public var symbolName: String?
    public var percentageText: String?
    public var items: [String]
    public var spacing: Double
    /// Low Power Mode tint (yellow icon), as macOS does for its battery icon.
    public var tinted: Bool
    public var accessibilityLabel: String

    public var isEmpty: Bool { symbolName == nil && percentageText == nil && items.isEmpty }

    /// The label as plain text (for tests and accessibility).
    public var plainText: String { ([percentageText] + items.map { Optional($0) }).compactMap { $0 }.joined(separator: " ") }

    public static let logoSymbol = "bolt.batteryblock.fill"
    public static let unreachableSymbol = "exclamationmark.triangle.fill"

    public static func make(status: StatusSnapshot?, iconStyle: MenuBarIconStyle, showPercentage: Bool,
                            lpmTint: Bool, items: [MenuBarItem], spacing: Int, lowPowerMode: Bool) -> MenuBarLabelModel {
        let symbol: String?
        switch iconStyle {
        case .none: symbol = nil
        case .logo: symbol = logoSymbol
        case .status: symbol = status.map { statusSymbol(for: $0.state) } ?? unreachableSymbol
        case .battery: symbol = status.map { batterySymbol(percent: $0.battery.percent, charging: $0.battery.charging) } ?? unreachableSymbol
        }
        let pct: String? = showPercentage ? Fmt.percent(status?.battery.percent) : nil
        let itemTexts: [String] = status.map { s in items.compactMap { $0.text(for: s) } } ?? []
        let a11y: String = {
            guard let s = status else { return "VibeCharge: daemon unreachable" }
            var parts = ["VibeCharge", s.state.title, "\(s.battery.percent)%"]
            if !s.enforced { parts.append("read-only") }
            return parts.joined(separator: ", ")
        }()
        return MenuBarLabelModel(symbolName: symbol, percentageText: pct, items: itemTexts,
                                 spacing: Double(min(max(spacing, 0), 20)),
                                 tinted: lpmTint && lowPowerMode && symbol != nil, accessibilityLabel: a11y)
    }

    /// F18 live status icons: charging, paused, discharging while plugged in, on battery (plus the extra modes).
    public static func statusSymbol(for state: ChargeState) -> String {
        switch state {
        case .charging: "bolt.fill"
        case .pause: "pause.circle.fill"
        case .sailing: "wind"
        case .discharging: "arrow.down.circle.fill"
        case .topup: "arrow.up.circle.fill"
        case .heatProtect: "thermometer"
        case .calibration: "gauge"
        case .macosCalibration: "exclamationmark.circle.fill"
        case .unplugged: "battery.75"
        case .exit: "xmark.circle"
        }
    }

    public static func batterySymbol(percent: Int, charging: Bool) -> String {
        if charging { return "battery.100.bolt" }
        switch percent {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }
}
