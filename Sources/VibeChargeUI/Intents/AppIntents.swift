import AppIntents
import Foundation
import VibeChargeCore

// Apple Shortcuts actions (PID F09). Each intent maps to a `ShortcutAction`, which `ShortcutsBridge` turns
// into daemon requests through the same client as the app. `ShortcutAction.requests` is what tests assert on.
//
// Packaging note: Shortcuts discovers intents from `Metadata.appintents` inside the app bundle, which only
// Xcode's "Extract App Intents Metadata" build step produces. See App/README.md.

public protocol VibeChargeIntent: AppIntent {
    var action: ShortcutAction { get }
}

extension VibeChargeIntent {
    func run() async throws -> ShortcutResult {
        do { return try await ShortcutsEnvironment.bridge.run(action) }
        catch let e as ShortcutError { throw IntentFailure(e.message) }
    }
}

/// Error shown by Shortcuts.
public struct IntentFailure: Error, CustomLocalizedStringResourceConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var localizedStringResource: LocalizedStringResource { "\(message)" }
}

// MARK: - Enums

public enum ChargeStateAppEnum: String, AppEnum {
    case charging, pause, sailing, discharging, topup, heatProtect, calibration, exit

    public static var typeDisplayRepresentation: TypeDisplayRepresentation { "Charging State" }
    public static var caseDisplayRepresentations: [ChargeStateAppEnum: DisplayRepresentation] {
        [.charging: "Charging", .pause: "Paused", .sailing: "Sailing", .discharging: "Discharging",
         .topup: "Top Up", .heatProtect: "Heat Protection", .calibration: "Calibration", .exit: "Exit"]
    }

    public init(_ state: ShortcutsState) { self = ChargeStateAppEnum(rawValue: state.rawValue)! }
}

public enum MagSafeLEDAppEnum: String, AppEnum {
    case green, orange, orangeBlinking, off

    public static var typeDisplayRepresentation: TypeDisplayRepresentation { "MagSafe LED" }
    public static var caseDisplayRepresentations: [MagSafeLEDAppEnum: DisplayRepresentation] {
        [.green: "Green", .orange: "Orange", .orangeBlinking: "Orange blinking", .off: "Off"]
    }

    public var choice: ShortcutLEDChoice {
        switch self {
        case .green: .green
        case .orange: .orange
        case .orangeBlinking: .orangeBlinking
        case .off: .off
        }
    }
}

public enum PowerSourceAppEnum: String, AppEnum {
    case both, battery, adapter

    public static var typeDisplayRepresentation: TypeDisplayRepresentation { "Power Source" }
    public static var caseDisplayRepresentations: [PowerSourceAppEnum: DisplayRepresentation] {
        [.both: "Battery and Adapter", .battery: "Battery", .adapter: "Power Adapter"]
    }

    public var source: ShortcutPowerSource { ShortcutPowerSource(rawValue: rawValue) ?? .both }
}

// MARK: - Power modes (F19)

public struct EnableHighPowerModeIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Enable High Power Mode"
    @Parameter(title: "Power Source", default: .both) public var source: PowerSourceAppEnum
    public init() {}
    public var action: ShortcutAction { .enableHighPowerMode(source.source) }
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        guard case .done(let m) = try await run() else { return .result(dialog: "Done") }
        return .result(dialog: "\(m)")
    }
}

public struct DisableHighPowerModeIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Disable High Power Mode"
    @Parameter(title: "Power Source", default: .both) public var source: PowerSourceAppEnum
    public init() {}
    public var action: ShortcutAction { .disableHighPowerMode(source.source) }
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        guard case .done(let m) = try await run() else { return .result(dialog: "Done") }
        return .result(dialog: "\(m)")
    }
}

public struct EnableLowPowerModeIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Enable Low Power Mode"
    public init() {}
    public var action: ShortcutAction { .enableLowPowerMode }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

public struct DisableLowPowerModeIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Disable Low Power Mode"
    public init() {}
    public var action: ShortcutAction { .disableLowPowerMode }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

// MARK: - Queries

public struct GetBatteryPercentageIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Get Battery Percentage"
    public init() {}
    public var action: ShortcutAction { .getBatteryPercentage }
    public func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        guard case .integer(let v) = try await run() else { throw IntentFailure("unexpected result") }
        return .result(value: v)
    }
}

public struct GetChargeLimitIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Get Charge Limit"
    public init() {}
    public var action: ShortcutAction { .getChargeLimit }
    public func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        guard case .integer(let v) = try await run() else { throw IntentFailure("unexpected result") }
        return .result(value: v)
    }
}

public struct GetStateIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Get State"
    public init() {}
    public var action: ShortcutAction { .getState }
    public func perform() async throws -> some IntentResult & ReturnsValue<ChargeStateAppEnum> {
        guard case .state(let s) = try await run() else { throw IntentFailure("unexpected result") }
        return .result(value: ChargeStateAppEnum(s))
    }
}

public struct GetTemperatureIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Get Temperature"
    public init() {}
    public var action: ShortcutAction { .getTemperature }
    /// Battery temperature in °C.
    public func perform() async throws -> some IntentResult & ReturnsValue<Double> {
        guard case .temperature(let t) = try await run() else { throw IntentFailure("unexpected result") }
        return .result(value: t)
    }
}

// MARK: - Charging actions

public struct PauseChargingIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Pause Charging"
    public init() {}
    public var action: ShortcutAction { .pauseCharging }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

public struct SetChargeLimitIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Set Charge Limit"
    @Parameter(title: "Limit (%)", default: 80, inclusiveRange: (20, 100)) public var limit: Int
    public init() {}
    public init(limit: Int) { self.limit = limit }
    public var action: ShortcutAction { .setChargeLimit(limit) }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

public struct StartDischargeIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Start Discharge"
    @Parameter(title: "Discharge to (%)", inclusiveRange: (20, 100)) public var target: Int?
    public init() {}
    public var action: ShortcutAction { .startDischarge(to: target) }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

public struct TopUpIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Top Up"
    public init() {}
    public var action: ShortcutAction { .topUp }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

public struct SetMagSafeLEDIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Set MagSafe LED"
    @Parameter(title: "Color", default: .green) public var color: MagSafeLEDAppEnum
    public init() {}
    public var action: ShortcutAction { .setMagSafeLED(color.choice) }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

public struct StartCalibrationIntent: VibeChargeIntent {
    public static let title: LocalizedStringResource = "Start Calibration"
    public init() {}
    public var action: ShortcutAction { .startCalibration }
    public func perform() async throws -> some IntentResult {
        _ = try await run()
        return .result()
    }
}

// MARK: - App Shortcuts

public struct VibeChargeShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: GetStateIntent(), phrases: ["Get \(.applicationName) state", "What is \(.applicationName) doing"])
        AppShortcut(intent: GetBatteryPercentageIntent(), phrases: ["Get battery percentage from \(.applicationName)"])
        AppShortcut(intent: GetChargeLimitIntent(), phrases: ["Get \(.applicationName) charge limit"])
        AppShortcut(intent: PauseChargingIntent(), phrases: ["Pause charging with \(.applicationName)"])
        AppShortcut(intent: TopUpIntent(), phrases: ["Top up with \(.applicationName)"])
        AppShortcut(intent: StartDischargeIntent(), phrases: ["Start \(.applicationName) discharge"])
        AppShortcut(intent: StartCalibrationIntent(), phrases: ["Start \(.applicationName) calibration"])
        AppShortcut(intent: EnableLowPowerModeIntent(), phrases: ["Enable Low Power Mode with \(.applicationName)"])
        AppShortcut(intent: DisableLowPowerModeIntent(), phrases: ["Disable Low Power Mode with \(.applicationName)"])
        AppShortcut(intent: GetTemperatureIntent(), phrases: ["Get battery temperature from \(.applicationName)"])
    }
}
