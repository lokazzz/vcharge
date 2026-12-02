import Foundation
import VibeChargeCore
import VibeChargeDaemonKit

/// The Shortcuts "Get State" enum (PID F09). `ChargeState` is a superset (§6.3).
public enum ShortcutsState: String, CaseIterable, Sendable {
    case charging, pause, sailing, discharging, topup, heatProtect, calibration, exit

    /// Mapping of the two superset states:
    /// - `macosCalibration` → `calibration` (a calibration is running; it is just macOS driving it).
    /// - `unplugged` → `pause` (VibeCharge is not charging and not force-discharging; the Mac runs on battery).
    public init(_ state: ChargeState) {
        switch state {
        case .charging: self = .charging
        case .pause, .unplugged: self = .pause
        case .sailing: self = .sailing
        case .discharging: self = .discharging
        case .topup: self = .topup
        case .heatProtect: self = .heatProtect
        case .calibration, .macosCalibration: self = .calibration
        case .exit: self = .exit
        }
    }
}

/// MagSafe LED choices offered by the "Set MagSafe LED" shortcut (PID F09).
public enum ShortcutLEDChoice: String, CaseIterable, Sendable {
    case green, orange, orangeBlinking = "orange-blink", off

    public var color: LEDColor {
        switch self {
        case .green: .green
        case .orange: .orange
        case .orangeBlinking: .orangeBlink
        case .off: .off
        }
    }
}

/// Which power source a High Power Mode shortcut applies to.
public enum ShortcutPowerSource: String, CaseIterable, Sendable {
    case both, battery, adapter
}

/// Every Shortcuts action of PID F09, independent of the App Intents framework so it can be tested.
public enum ShortcutAction: Equatable, Sendable {
    case enableHighPowerMode(ShortcutPowerSource)
    case disableHighPowerMode(ShortcutPowerSource)
    case enableLowPowerMode
    case disableLowPowerMode
    case getBatteryPercentage
    case getChargeLimit
    case getState
    case getTemperature
    case pauseCharging
    case setChargeLimit(Int)
    case startDischarge(to: Int?)
    case topUp
    case setMagSafeLED(ShortcutLEDChoice)
    case startCalibration

    /// The daemon requests this action sends, in order. Empty = not expressible with the current daemon API.
    public var requests: [DaemonRequest] {
        switch self {
        case .enableHighPowerMode(let source): Self.energyMode(.high, source)
        case .disableHighPowerMode(let source): Self.energyMode(.auto, source)
        case .enableLowPowerMode: [.configSet(key: "power-mode.lpm", value: LowPowerModePolicy.alwaysOn.rawValue)]
        case .disableLowPowerMode: [.configSet(key: "power-mode.lpm", value: LowPowerModePolicy.alwaysOff.rawValue)]
        case .getBatteryPercentage, .getChargeLimit, .getState, .getTemperature: [.status]
        case .pauseCharging: [.pause]
        case .setChargeLimit(let n): [.setLimit(n)]
        case .startDischarge(let to): [.discharge(to: to)]
        case .topUp: [.topUp(start: true)]
        case .setMagSafeLED(let choice): [.setLED(choice.color)]
        case .startCalibration: [.calibrate(start: true)]
        }
    }

    private static func energyMode(_ mode: EnergyMode, _ source: ShortcutPowerSource) -> [DaemonRequest] {
        switch source {
        case .battery: [.configSet(key: "power-mode.battery", value: mode.rawValue)]
        case .adapter: [.configSet(key: "power-mode.adapter", value: mode.rawValue)]
        case .both: [.configSet(key: "power-mode.battery", value: mode.rawValue),
                     .configSet(key: "power-mode.adapter", value: mode.rawValue)]
        }
    }
}

public enum ShortcutResult: Equatable, Sendable {
    case done(String)
    case integer(Int)
    case temperature(Double)
    case state(ShortcutsState)
}

/// Error surfaced to Shortcuts. `.unsupported` daemon failures read "Not available on this Mac: …".
public struct ShortcutError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    public var message: String
    public var code: VChargeExitCode
    public init(_ code: VChargeExitCode, _ message: String) { self.code = code; self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

/// Runs Shortcuts actions against the daemon through the same `DaemonClient` the app uses.
public struct ShortcutsBridge: Sendable {
    public let client: any DaemonClient
    public init(client: any DaemonClient) { self.client = client }

    public func run(_ action: ShortcutAction) async throws -> ShortcutResult {
        let requests = action.requests
        guard !requests.isEmpty else {
            throw ShortcutError(.unsupported, "\(AppModel.notAvailableTitle): setting the MagSafe LED colour directly is not supported by the VibeCharge daemon yet. Use the LED settings in VibeCharge instead.")
        }
        var last: DaemonResponse = .ok(message: nil)
        for request in requests { last = try await send(request) }
        switch action {
        case .getBatteryPercentage: return .integer(try status(last).battery.percent)
        case .getChargeLimit: return .integer(try status(last).limit)
        case .getState: return .state(ShortcutsState(try status(last).state))
        case .getTemperature:
            guard let t = try status(last).battery.temperatureC else {
                throw ShortcutError(.unsupported, "\(AppModel.notAvailableTitle): the battery temperature can't be read.")
            }
            return .temperature(t)
        default:
            if case .ok(let m?) = last { return .done(m) }
            if case .value(let e) = last { return .done("\(e.key) = \(e.value.text)") }
            return .done("Done")
        }
    }

    private func send(_ request: DaemonRequest) async throws -> DaemonResponse {
        let response: DaemonResponse
        do { response = try await client.send(request) } catch let f as DaemonFailure {
            throw Self.error(f)
        } catch {
            throw ShortcutError(.daemonUnreachable, "\(AppModel.unreachableTitle). \(AppModel.unreachableHint)")
        }
        if case .failure(let f) = response { throw Self.error(f) }
        return response
    }

    static func error(_ f: DaemonFailure) -> ShortcutError {
        switch f.code {
        case .unsupported: ShortcutError(.unsupported, "\(AppModel.notAvailableTitle): \(f.message)")
        case .daemonUnreachable: ShortcutError(.daemonUnreachable, "\(AppModel.unreachableTitle). \(AppModel.unreachableHint)")
        default: ShortcutError(f.code, f.message)
        }
    }

    private func status(_ r: DaemonResponse) throws -> StatusSnapshot {
        guard case .status(let s) = r else { throw ShortcutError(.failure, "unexpected response from the daemon") }
        return s
    }
}

/// Where App Intents get their client. Defaults to the same choice as the app (`DaemonConnection`);
/// tests replace it.
public enum ShortcutsEnvironment {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var factory: @Sendable () -> any DaemonClient = { DaemonConnection.makeClient() }

    public static func setClientFactory(_ make: @escaping @Sendable () -> any DaemonClient) {
        lock.withLock { factory = make }
    }

    public static var bridge: ShortcutsBridge { ShortcutsBridge(client: lock.withLock { factory }()) }
}
