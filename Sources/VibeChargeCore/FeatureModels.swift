import Foundation

// Shared data types and service protocols for features implemented in their own modules.
// Owned by the integration layer: feature modules depend on these but do not modify them.

// MARK: - Schedule (F08) — engine lives in VibeChargeSchedule

public enum ScheduleAction: Codable, Sendable, Equatable, Hashable {
    case setLimit(Int)
    case calibrate
    case topUp
    case pause            // limit := current %
    case dischargeTo(Int)
    case lowPowerOn
    case lowPowerOff

    /// CLI spelling, e.g. "set-limit", "discharge".
    public var cliName: String {
        switch self {
        case .setLimit: "set-limit"
        case .calibrate: "calibrate"
        case .topUp: "topup"
        case .pause: "pause"
        case .dischargeTo: "discharge"
        case .lowPowerOn: "lpm-on"
        case .lowPowerOff: "lpm-off"
        }
    }

    public var value: Int? {
        switch self {
        case .setLimit(let v), .dischargeTo(let v): v
        default: nil
        }
    }

    /// Builds an action from its CLI spelling; `value` is required for set-limit and discharge.
    public init?(cliName: String, value: Int?) {
        switch cliName {
        case "set-limit": guard let value else { return nil }; self = .setLimit(value)
        case "discharge": guard let value else { return nil }; self = .dischargeTo(value)
        case "calibrate": self = .calibrate
        case "topup": self = .topUp
        case "pause": self = .pause
        case "lpm-on": self = .lowPowerOn
        case "lpm-off": self = .lowPowerOff
        default: return nil
        }
    }
}

/// Stable JSON form shared by the CLI, the HTTP API and the schedule file: `{"type": "set-limit", "value": 80}`.
extension ScheduleAction {
    private enum CodingKeys: String, CodingKey { case type, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        let value = try c.decodeIfPresent(Int.self, forKey: .value)
        guard let action = ScheduleAction(cliName: type, value: value) else {
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription:
                "invalid action '\(type)'\(value == nil ? "" : " with value \(value!)") (set-limit and discharge need a value)")
        }
        self = action
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cliName, forKey: .type)
        try c.encodeIfPresent(value, forKey: .value)
    }
}

public enum Recurrence: String, Codable, Sendable, CaseIterable {
    case once, daily, weekdays, weekly, biweekly, monthly, yearly
}

public struct ScheduleTask: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String?
    public var action: ScheduleAction
    /// First occurrence (date and time of day, interpreted in `timeZoneID` or the system time zone).
    public var start: Date
    public var recurrence: Recurrence
    /// For `.weekly`/`.biweekly`: Calendar weekdays 1 (Sunday) … 7 (Saturday). Empty = weekday of `start`.
    public var weekdays: [Int]
    public var active: Bool
    /// Wake the Mac for this task (PID D4).
    public var wake: Bool
    public var timeZoneID: String?

    public init(id: String = UUID().uuidString, name: String? = nil, action: ScheduleAction, start: Date,
                recurrence: Recurrence, weekdays: [Int] = [], active: Bool = true, wake: Bool = true, timeZoneID: String? = nil) {
        self.id = id; self.name = name; self.action = action; self.start = start; self.recurrence = recurrence
        self.weekdays = weekdays; self.active = active; self.wake = wake; self.timeZoneID = timeZoneID
    }
}

public struct ScheduleRun: Codable, Sendable, Equatable {
    public var taskID: String
    public var action: ScheduleAction
    public var scheduledFor: Date
    public var ranAt: Date
    /// "ok" or a failure message.
    public var outcome: String
    public var caughtUp: Bool

    public init(taskID: String, action: ScheduleAction, scheduledFor: Date, ranAt: Date, outcome: String, caughtUp: Bool) {
        self.taskID = taskID; self.action = action; self.scheduledFor = scheduledFor; self.ranAt = ranAt
        self.outcome = outcome; self.caughtUp = caughtUp
    }
}

/// A task plus its computed next run, as returned to clients.
public struct ScheduleEntry: Codable, Sendable, Equatable {
    public var task: ScheduleTask
    public var nextRun: Date?
    public init(task: ScheduleTask, nextRun: Date?) { self.task = task; self.nextRun = nextRun }
}

// MARK: - History (F23 graphs, `vcharge history`) — store lives in VibeChargeHistory

public enum HistoryMetric: String, Codable, Sendable, CaseIterable {
    case level          // macOS battery %
    case temperature    // °C
    case power          // battery power W (signed)
    case systemLoad     // W
    case adapterPower   // W
    case capacity       // max capacity %
    case cycles
}

public struct HistoryPoint: Codable, Sendable, Equatable {
    public var date: Date
    public var value: Double
    public init(date: Date, value: Double) { self.date = date; self.value = value }
}

public struct HistorySeries: Codable, Sendable, Equatable {
    public var metric: HistoryMetric
    public var points: [HistoryPoint]
    public init(metric: HistoryMetric, points: [HistoryPoint]) { self.metric = metric; self.points = points }
}

public protocol HistoryRecording: Sendable {
    func record(_ telemetry: BatteryTelemetry, at date: Date) async
    /// Points since `since`, downsampled (averaged into buckets) to at most `maxPoints`.
    func query(_ metric: HistoryMetric, since: Date, until: Date, maxPoints: Int) async throws -> HistorySeries
    /// Deletes samples older than the retention period (default 90 days).
    func prune(now: Date) async
}

// MARK: - Energy (F20) — implementation lives in VibeChargeSystem

public struct EnergyApp: Codable, Sendable, Equatable {
    public var pid: Int32
    public var name: String
    public var bundleID: String?
    /// Relative energy impact (Activity Monitor-like scale; higher = more energy).
    public var energyImpact: Double
    public var isBackground: Bool

    public init(pid: Int32, name: String, bundleID: String?, energyImpact: Double, isBackground: Bool) {
        self.pid = pid; self.name = name; self.bundleID = bundleID; self.energyImpact = energyImpact; self.isBackground = isBackground
    }
}

public protocol EnergyMonitoring: Sendable {
    func apps(threshold: AppsThreshold, includeBackground: Bool) async -> [EnergyApp]
}

// MARK: - System services — implementations live in VibeChargeSystem

public enum SystemPowerEvent: Sendable, Equatable {
    case willSleep, didWake, displayOff, displayOn, lidClosed, lidOpened
}

public protocol SystemPowerEvents: Sendable {
    /// Stream of sleep/wake/display/lid events. `willSleep` must be delivered before the system sleeps,
    /// and the implementation must allow sleep (acknowledge) only after `acknowledgeSleep()` or a short timeout.
    func events() -> AsyncStream<SystemPowerEvent>
    func acknowledgeSleep() async
}

public protocol SleepAssertionControlling: Sendable {
    /// Holds or releases a "prevent system sleep" assertion. Idempotent.
    func setPreventSystemSleep(_ on: Bool, reason: String) async
    /// Holds or releases a "prevent display sleep" assertion. Idempotent.
    func setPreventDisplaySleep(_ on: Bool, reason: String) async
    var isPreventingSystemSleep: Bool { get async }
}

public protocol WakeScheduling: Sendable {
    /// Registers a wake at `date` (replacing an earlier one with the same id).
    func scheduleWake(id: String, at date: Date) async throws
    func cancelWake(id: String) async throws
    func cancelAll() async throws
}

public struct PowerModeState: Codable, Sendable, Equatable {
    public var lowPowerOnBattery: Bool?
    public var lowPowerOnAdapter: Bool?
    public var supportsHighPower: Bool
    public var energyModeBattery: EnergyMode?
    public var energyModeAdapter: EnergyMode?
    public init(lowPowerOnBattery: Bool?, lowPowerOnAdapter: Bool?, supportsHighPower: Bool,
                energyModeBattery: EnergyMode?, energyModeAdapter: EnergyMode?) {
        self.lowPowerOnBattery = lowPowerOnBattery; self.lowPowerOnAdapter = lowPowerOnAdapter
        self.supportsHighPower = supportsHighPower; self.energyModeBattery = energyModeBattery; self.energyModeAdapter = energyModeAdapter
    }
}

public protocol PowerModeControlling: Sendable {
    func read() async -> PowerModeState
    /// Applies an energy mode per power source. Requires root. nil = leave unchanged.
    func apply(battery: EnergyMode?, adapter: EnergyMode?) async throws
}

// MARK: - Local HTTP API tokens (PID §6.8) — store lives in VibeChargeHTTP, adapted by vchargd

public protocol APITokenManaging: Sendable {
    func list() async -> [APITokenInfo]
    /// Returns the plaintext token. It is never stored or returned again.
    func create(name: String, readOnly: Bool) async throws -> String
    func revoke(name: String) async throws
    /// SHA-256 fingerprint of the TLS certificate, if one exists.
    func certificateFingerprint() async -> String?
}

// MARK: - Low Power Mode policy (F19) → per-source energy mode

public extension Settings {
    /// Effective energy mode per power source: the Low Power Mode policy wins over the HPM energy mode.
    var effectiveEnergyModes: (battery: EnergyMode, adapter: EnergyMode) {
        let lpmBattery = powerModeLPM == .alwaysOn || powerModeLPM == .batteryOnly
        let lpmAdapter = powerModeLPM == .alwaysOn || powerModeLPM == .adapterOnly
        return (lpmBattery ? .low : powerModeBattery, lpmAdapter ? .low : powerModeAdapter)
    }
}
