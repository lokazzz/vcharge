import Foundation

// MARK: - Enumerated setting values

public protocol SettingEnum: RawRepresentable, CaseIterable, Codable, Sendable, Equatable where RawValue == String {}

public enum CalibrationAfterMacOS: String, SettingEnum { case dischargeToLimit = "discharge-to-limit", continueCalibration = "continue-calibration" }
public enum LEDMode: String, SettingEnum { case normal, alwaysOff = "always-off", offDuringSleep = "off-during-sleep" }
public enum DisplaySleepPolicy: String, SettingEnum { case followMacOS = "follow-macos", never }
public enum LowPowerModePolicy: String, SettingEnum { case alwaysOff = "always-off", alwaysOn = "always-on", batteryOnly = "battery-only", adapterOnly = "adapter-only" }
public enum EnergyMode: String, SettingEnum { case auto, low, high }
public enum AppsThreshold: String, SettingEnum { case low, medium, high }
public enum APIBind: String, SettingEnum { case loopback = "127.0.0.1", any = "0.0.0.0" }

// MARK: - Settings (system-wide, owned by the daemon)

/// System-wide settings (PID §6.4). Per-user `ui.*` settings live in the app, not here.
public struct Settings: Equatable, Sendable {
    public var limit = 80
    public var limitAllowBelow80 = false
    public var autoDischarge = false
    public var sailingEnabled = false
    public var sailingInterval = 5
    public var calibrationAfterMacOS = CalibrationAfterMacOS.dischargeToLimit
    public var scheduleCatchUp = false
    public var scheduleWake = true
    public var ledIndicateLimit = true
    public var ledBlinkOnDischarge = true
    public var ledMode = LEDMode.normal
    public var sleepUntilLimit = false
    public var sleepUntilLimitDisplaySleep = DisplaySleepPolicy.followMacOS
    public var sleepUntilLimitMuteWhenDisplayOff = false
    public var sleepUntilLimitLockOnLidClose = false
    public var sleepStopCharging = false
    public var persistWhenClosed = true
    public var sleepReenableAt = 20
    public var sleepReenableWhenUnplugged = false
    public var heatEnabled = false
    public var heatMaxTempC = 35
    public var powerModeLPM = LowPowerModePolicy.alwaysOff
    public var powerModeBattery = EnergyMode.auto
    public var powerModeAdapter = EnergyMode.auto
    public var appsThreshold = AppsThreshold.medium
    public var appsIncludeBackground = false
    public var intelMode = true
    public var safetyCriticalFloor = 5
    public var securityRequireSudo = false
    public var securityAllowedUsers: [String] = []
    public var apiEnabled = false
    public var apiBind = APIBind.loopback
    public var apiPort = 8737

    public init() {}

    /// What the active hardware backend can enforce.
    public enum LimitCapability: Equatable, Sendable {
        case continuous                 // SMC path: any value in the catalogue range
        case nativeSteps([Int])         // macOS MCL: discrete values (e.g. 80, 85, …, 100)
    }

    public enum LimitValidation: Equatable, Sendable { case ok, unsupported(nearest: Int) }

    public func validateLimit(for capability: LimitCapability) -> LimitValidation {
        switch capability {
        case .continuous:
            return .ok
        case .nativeSteps(let steps):
            if steps.contains(limit) { return .ok }
            let nearest = steps.min { abs($0 - limit) < abs($1 - limit) } ?? 100
            return .unsupported(nearest: nearest)
        }
    }
}

// MARK: - Values

public enum SettingValue: Equatable, Sendable, Codable, CustomStringConvertible {
    case bool(Bool), int(Int), string(String), list([String])

    public var text: String {
        switch self {
        case .bool(let b): b ? "on" : "off"
        case .int(let i): String(i)
        case .string(let s): s
        case .list(let l): l.joined(separator: ",")
        }
    }
    public var description: String { text }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let l = try? c.decode([String].self) { self = .list(l) }
        else { self = .string(try c.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        case .list(let l): try c.encode(l)
        }
    }
}

public enum SettingsError: Error, Equatable, CustomStringConvertible {
    case unknownKey(String)
    case invalidValue(key: String, value: String, expected: String)

    public var description: String {
        switch self {
        case .unknownKey(let k): "unknown setting '\(k)' (see 'vcharge config list')"
        case .invalidValue(let k, let v, let e): "invalid value '\(v)' for \(k): expected \(e)"
        }
    }
}

// MARK: - Catalogue

public struct SettingDescriptor: Sendable {
    public enum Kind: Sendable, Equatable {
        case bool
        case int(ClosedRange<Int>, unit: String?)
        case enumeration([String])
        case list
    }

    public let key: String
    public let kind: Kind
    /// PID feature ID or section, e.g. "F04" or "§8".
    public let feature: String
    public let summary: String
    public let get: @Sendable (Settings) -> SettingValue
    let assign: @Sendable (inout Settings, SettingValue) -> Void

    public var expected: String {
        switch kind {
        case .bool: "on|off"
        case .int(let r, let unit): "\(r.lowerBound)–\(r.upperBound)\(unit.map { " \($0)" } ?? "")"
        case .enumeration(let values): values.joined(separator: "|")
        case .list: "comma-separated list"
        }
    }

    public var defaultValue: SettingValue { self.get(Settings()) }

    /// Parses text according to `kind`, validating ranges and enum members.
    public func parse(_ text: String) throws -> SettingValue {
        let t = text.trimmingCharacters(in: .whitespaces)
        let fail = SettingsError.invalidValue(key: key, value: text, expected: expected)
        switch kind {
        case .bool:
            switch t.lowercased() {
            case "on", "true", "yes", "1": return .bool(true)
            case "off", "false", "no", "0": return .bool(false)
            default: throw fail
            }
        case .int(let range, _):
            guard let i = Int(t), range.contains(i) else { throw fail }
            return .int(i)
        case .enumeration(let values):
            guard values.contains(t) else { throw fail }
            return .string(t)
        case .list:
            return .list(t.isEmpty ? [] : t.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        }
    }

    /// Validates an already-typed value (e.g. from JSON) against `kind`.
    public func validate(_ value: SettingValue) throws -> SettingValue {
        switch (kind, value) {
        case (.bool, .bool), (.list, .list): return value
        case (.int(let r, _), .int(let i)) where r.contains(i): return value
        case (.enumeration(let values), .string(let s)) where values.contains(s): return value
        default: return try parse(value.text)
        }
    }
}

public enum SettingsCatalogue {
    // Builders keep the table below compact and type-checked.
    private static func bool(_ key: String, _ kp: WritableKeyPath<Settings, Bool> & Sendable, _ feature: String, _ summary: String) -> SettingDescriptor {
        SettingDescriptor(key: key, kind: .bool, feature: feature, summary: summary,
                          get: { .bool($0[keyPath: kp]) },
                          assign: { s, v in if case .bool(let b) = v { s[keyPath: kp] = b } })
    }
    private static func int(_ key: String, _ kp: WritableKeyPath<Settings, Int> & Sendable, _ range: ClosedRange<Int>, unit: String? = nil, _ feature: String, _ summary: String) -> SettingDescriptor {
        SettingDescriptor(key: key, kind: .int(range, unit: unit), feature: feature, summary: summary,
                          get: { .int($0[keyPath: kp]) },
                          assign: { s, v in if case .int(let i) = v { s[keyPath: kp] = i } })
    }
    private static func choice<E: SettingEnum>(_ key: String, _ kp: WritableKeyPath<Settings, E> & Sendable, _ feature: String, _ summary: String) -> SettingDescriptor {
        SettingDescriptor(key: key, kind: .enumeration(E.allCases.map(\.rawValue)), feature: feature, summary: summary,
                          get: { .string($0[keyPath: kp].rawValue) },
                          assign: { s, v in if case .string(let r) = v, let e = E(rawValue: r) { s[keyPath: kp] = e } })
    }
    private static func list(_ key: String, _ kp: WritableKeyPath<Settings, [String]> & Sendable, _ feature: String, _ summary: String) -> SettingDescriptor {
        SettingDescriptor(key: key, kind: .list, feature: feature, summary: summary,
                          get: { .list($0[keyPath: kp]) },
                          assign: { s, v in if case .list(let l) = v { s[keyPath: kp] = l } })
    }

    public static let all: [SettingDescriptor] = [
        int("limit", \.limit, 20...100, unit: "%", "F01", "Charge limit"),
        bool("limit.allow-below-80", \.limitAllowBelow80, "F01", "Allow limits below 80% (native macOS limit path)"),
        bool("auto-discharge", \.autoDischarge, "F03", "Discharge automatically when above the limit while plugged in"),
        bool("sailing.enabled", \.sailingEnabled, "F04", "Sailing mode"),
        int("sailing.interval", \.sailingInterval, 1...20, unit: "%", "F04", "Sailing range below the limit"),
        choice("calibration.after-macos", \.calibrationAfterMacOS, "F07", "Action after a macOS-forced calibration"),
        bool("schedule.catch-up", \.scheduleCatchUp, "F08", "Run missed scheduled tasks at next wake/boot"),
        bool("schedule.wake", \.scheduleWake, "F08", "Wake the Mac for scheduled tasks (default for new tasks)"),
        bool("led.indicate-limit", \.ledIndicateLimit, "F10", "MagSafe LED shows the charge limit"),
        bool("led.blink-on-discharge", \.ledBlinkOnDischarge, "F10", "Blink orange while discharging (MagSafe 3)"),
        choice("led.mode", \.ledMode, "F10", "MagSafe LED mode"),
        bool("sleep.until-limit", \.sleepUntilLimit, "F11", "Keep the Mac awake until the limit is reached (Apple silicon)"),
        choice("sleep.until-limit.display-sleep", \.sleepUntilLimitDisplaySleep, "F11", "Allow display sleep while sleep is disabled"),
        bool("sleep.until-limit.mute-when-display-off", \.sleepUntilLimitMuteWhenDisplayOff, "F11", "Mute when the display is off and sleep is disabled"),
        bool("sleep.until-limit.lock-on-lid-close", \.sleepUntilLimitLockOnLidClose, "F11", "Lock the screen when the lid closes while sleep is disabled"),
        bool("sleep.stop-charging", \.sleepStopCharging, "F12", "Pause charging before sleep (Apple silicon)"),
        bool("persist-when-closed", \.persistWhenClosed, "F13", "Keep enforcing the limit while the menu bar app is closed"),
        int("sleep.reenable-at", \.sleepReenableAt, 5...95, unit: "%", "F14", "Re-enable sleep at this battery level"),
        bool("sleep.reenable-when-unplugged", \.sleepReenableWhenUnplugged, "F14", "Re-enable sleep when unplugged"),
        bool("heat.enabled", \.heatEnabled, "F15", "Heat protection"),
        int("heat.max-temp", \.heatMaxTempC, 25...50, unit: "°C", "F15", "Pause charging above this battery temperature"),
        choice("power-mode.lpm", \.powerModeLPM, "F19", "Low Power Mode policy"),
        choice("power-mode.battery", \.powerModeBattery, "F19", "Energy mode on battery (High Power Mode models)"),
        choice("power-mode.adapter", \.powerModeAdapter, "F19", "Energy mode on the power adapter (High Power Mode models)"),
        choice("apps.threshold", \.appsThreshold, "F20", "Show apps above this energy usage"),
        bool("apps.include-background", \.appsIncludeBackground, "F20", "Include background processes"),
        bool("intel-mode", \.intelMode, "F24", "Write the limit to firmware (Intel only)"),
        int("safety.critical-floor", \.safetyCriticalFloor, 3...9, unit: "%", "§8", "Re-enable the adapter at or below this level"),
        bool("security.require-sudo", \.securityRequireSudo, "§6.5", "Only root may change settings"),
        list("security.allowed-users", \.securityAllowedUsers, "§6.5", "Non-admin users allowed to change settings"),
        bool("api.enabled", \.apiEnabled, "§6.8", "Local HTTP API"),
        choice("api.bind", \.apiBind, "§6.8", "HTTP API bind address"),
        int("api.port", \.apiPort, 1024...65535, "§6.8", "HTTP API port"),
    ]

    private static let index: [String: SettingDescriptor] = Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })

    public static func descriptor(_ key: String) -> SettingDescriptor? { index[key] }

    public static func get(_ key: String, from s: Settings) throws -> SettingValue {
        guard let d = index[key] else { throw SettingsError.unknownKey(key) }
        return d.get(s)
    }

    public static func set(_ key: String, to text: String, in s: inout Settings) throws {
        guard let d = index[key] else { throw SettingsError.unknownKey(key) }
        d.assign(&s, try d.parse(text))
    }

    public static func set(_ key: String, value: SettingValue, in s: inout Settings) throws {
        guard let d = index[key] else { throw SettingsError.unknownKey(key) }
        d.assign(&s, try d.validate(value))
    }
}

// MARK: - Persistence: settings are stored as a flat {key: value} object built from the catalogue.
// Unknown keys are ignored and invalid values fall back to defaults, so old/new versions stay compatible.

extension Settings: Codable {
    public init(from decoder: Decoder) throws {
        self.init()
        let raw = try decoder.singleValueContainer().decode([String: SettingValue].self)
        for (key, value) in raw { try? SettingsCatalogue.set(key, value: value, in: &self) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(Dictionary(uniqueKeysWithValues: SettingsCatalogue.all.map { ($0.key, $0.get(self)) }))
    }
}
