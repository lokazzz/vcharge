import Foundation
import VibeChargeCore

/// Popover widgets and graphs (PID F23). Raw values are the IDs stored in `ui.popover.layout`.
public enum PopoverWidgetKind: String, CaseIterable, Sendable, Identifiable, Hashable {
    // Widgets
    case specifications
    case powerFlow = "power-flow"
    case highUsageApps = "high-usage-apps"
    case powerMode = "power-mode"
    case status
    case sleepControl = "sleep-control"
    // Graphs
    case batteryLevelGraph = "graph.battery-level"
    case temperatureGraph = "graph.temperature"
    case powerConsumptionGraph = "graph.power-consumption"
    case maxCapacityGraph = "graph.max-capacity"
    case cycleCountGraph = "graph.cycle-count"
    // Shown automatically while calibrating; never stored in the layout.
    case calibration

    public var id: String { rawValue }

    public var isGraph: Bool { rawValue.hasPrefix("graph.") }
    public var isUserPlaceable: Bool { self != .calibration }

    public static var placeable: [PopoverWidgetKind] { allCases.filter(\.isUserPlaceable) }

    public var title: String {
        switch self {
        case .specifications: "Specifications"
        case .powerFlow: "Power Flow"
        case .highUsageApps: "High Usage Apps"
        case .powerMode: "Power Mode"
        case .status: "Status"
        case .sleepControl: "Sleep Control"
        case .batteryLevelGraph: "Battery Level"
        case .temperatureGraph: "Temperature"
        case .powerConsumptionGraph: "Power Consumption"
        case .maxCapacityGraph: "Max Capacity"
        case .cycleCountGraph: "Cycle Count"
        case .calibration: "Calibration"
        }
    }

    public var symbol: String {
        switch self {
        case .specifications: "list.bullet.rectangle"
        case .powerFlow: "bolt.horizontal"
        case .highUsageApps: "flame"
        case .powerMode: "leaf"
        case .status: "battery.75"
        case .sleepControl: "moon.zzz"
        case .batteryLevelGraph: "chart.xyaxis.line"
        case .temperatureGraph: "thermometer"
        case .powerConsumptionGraph: "bolt"
        case .maxCapacityGraph: "heart"
        case .cycleCountGraph: "arrow.triangle.2.circlepath"
        case .calibration: "gauge"
        }
    }

    /// History metric behind a graph.
    public var metric: HistoryMetric? {
        switch self {
        case .batteryLevelGraph: .level
        case .temperatureGraph: .temperature
        case .powerConsumptionGraph: .systemLoad
        case .maxCapacityGraph: .capacity
        case .cycleCountGraph: .cycles
        default: nil
        }
    }
}

/// Rows of the Specifications widget ("choose rows", PID F23).
public enum SpecificationRow: String, CaseIterable, Sendable, Identifiable, Hashable {
    case percent
    case hardwarePercent = "hardware-percent"
    case temperature
    case time
    case maxCapacity = "max-capacity"
    case cycles
    case voltage
    case current
    case power
    case adapter
    case systemLoad = "system-load"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .percent: "Battery"
        case .hardwarePercent: "Hardware %"
        case .temperature: "Temperature"
        case .time: "Time Remaining"
        case .maxCapacity: "Max Capacity"
        case .cycles: "Cycles"
        case .voltage: "Voltage"
        case .current: "Current"
        case .power: "Battery Power"
        case .adapter: "Adapter"
        case .systemLoad: "System Load"
        }
    }

    public static let defaultRows: [SpecificationRow] = [.percent, .hardwarePercent, .temperature, .time, .maxCapacity, .cycles]

    public func value(_ s: StatusSnapshot) -> String {
        switch self {
        case .percent: return Fmt.percent(s.battery.percent)
        case .hardwarePercent: return Fmt.percent(s.battery.hardwarePercent)
        case .temperature: return Fmt.temperature(s.battery.temperatureC)
        case .time:
            guard let m = s.battery.timeRemainingMin else { return Fmt.missing }
            return "\(Fmt.duration(minutes: m)) \(s.adapter.connected ? "to full" : "left")"
        case .maxCapacity: return Fmt.percent(s.health.maxCapacityPct)
        case .cycles: return s.health.cycles.map(String.init) ?? Fmt.missing
        case .voltage: return Fmt.volts(s.battery.voltageV)
        case .current: return Fmt.amps(s.battery.currentA)
        case .power: return Fmt.watts(s.batteryPowerW)
        case .adapter:
            guard s.adapter.connected else { return "Not connected" }
            return [s.adapter.watts.map { "\($0) W" }, s.adapter.name].compactMap { $0 }.joined(separator: " · ").ifEmpty("Connected")
        case .systemLoad: return Fmt.watts(s.power?.systemLoadW)
        }
    }
}

public enum PowerModeWidgetStyle: String, CaseIterable, Sendable, Identifiable {
    case full, compact
    public var id: String { rawValue }
    public var title: String { self == .full ? "Full" : "Compact" }
}

/// One entry of `ui.popover.layout`. Serialised as `kind` or `kind:option+option`
/// (e.g. `power-mode:compact`, `specifications:percent+temperature`), so per-widget options live in the
/// single PID key without adding new ones.
public struct PopoverWidget: Hashable, Sendable, Identifiable {
    public var kind: PopoverWidgetKind
    public var options: [String]

    public var id: String { kind.rawValue }

    public init(_ kind: PopoverWidgetKind, options: [String] = []) { self.kind = kind; self.options = options }

    public static func specifications(_ rows: [SpecificationRow]) -> PopoverWidget {
        PopoverWidget(.specifications, options: rows == SpecificationRow.defaultRows ? [] : rows.map(\.rawValue))
    }

    public static func powerMode(_ style: PowerModeWidgetStyle) -> PopoverWidget {
        PopoverWidget(.powerMode, options: style == .full ? [] : [style.rawValue])
    }

    public var specificationRows: [SpecificationRow] {
        let rows = options.compactMap(SpecificationRow.init(rawValue:))
        return rows.isEmpty ? SpecificationRow.defaultRows : rows
    }

    public var powerModeStyle: PowerModeWidgetStyle {
        options.compactMap(PowerModeWidgetStyle.init(rawValue:)).first ?? .full
    }

    public var serialized: String { options.isEmpty ? kind.rawValue : "\(kind.rawValue):\(options.joined(separator: "+"))" }

    public init?(serialized: String) {
        let parts = serialized.split(separator: ":", maxSplits: 1).map(String.init)
        guard let first = parts.first, let kind = PopoverWidgetKind(rawValue: first), kind.isUserPlaceable else { return nil }
        self.kind = kind
        self.options = parts.count > 1 ? parts[1].split(separator: "+").map(String.init) : []
    }

    /// Parses a stored layout, dropping unknown and duplicate entries.
    public static func parseLayout(_ raw: [String]) -> [PopoverWidget] {
        var seen = Set<PopoverWidgetKind>()
        return raw.compactMap(PopoverWidget.init(serialized:)).filter { seen.insert($0.kind).inserted }
    }
}

/// Popover presets (PID F23). The PID names the presets but not their contents; these are the proposal.
public enum PopoverPreset: String, CaseIterable, Sendable, Identifiable {
    case minimalist
    case healthFocused = "health-focused"
    case powerUser = "power-user"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .minimalist: "Minimalist"
        case .healthFocused: "Health Focused"
        case .powerUser: "Power User"
        }
    }

    public var widgets: [PopoverWidget] {
        switch self {
        case .minimalist:
            [PopoverWidget(.status)]
        case .healthFocused:
            [PopoverWidget(.status),
             .specifications([.percent, .hardwarePercent, .temperature, .maxCapacity, .cycles]),
             PopoverWidget(.maxCapacityGraph),
             PopoverWidget(.cycleCountGraph),
             PopoverWidget(.temperatureGraph)]
        case .powerUser:
            [PopoverWidget(.status),
             PopoverWidget(.powerFlow),
             .specifications([.percent, .hardwarePercent, .temperature, .time, .power, .adapter, .systemLoad]),
             .powerMode(.compact),
             PopoverWidget(.sleepControl),
             PopoverWidget(.highUsageApps),
             PopoverWidget(.batteryLevelGraph),
             PopoverWidget(.powerConsumptionGraph)]
        }
    }

    /// The preset the given layout matches exactly, if any.
    public static func matching(_ layout: [PopoverWidget]) -> PopoverPreset? { allCases.first { $0.widgets == layout } }
}

/// What the popover actually shows: the user's layout plus the Calibration widget while calibrating.
public enum PopoverComposer {
    public static func widgets(layout: [PopoverWidget], status: StatusSnapshot?) -> [PopoverWidget] {
        guard let s = status, s.calibrationPhase != nil || s.macosCalibration.active else { return layout }
        return [PopoverWidget(.calibration)] + layout
    }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
