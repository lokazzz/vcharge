import Foundation

/// What a command or setting change needs from the backend. Each entry is a list of alternatives:
/// the request is enforceable when the backend has at least one of them. Empty = no hardware needed.
public enum ControlRequirements {
    static let limitControl: [ControlCapability] = [.targetLimit, .chargeInhibit]
    static let dischargeControl: [ControlCapability] = [.adapterDisable, .targetLimit]

    public static func forRequest(_ request: DaemonRequest) -> (what: String, needs: [ControlCapability])? {
        switch request {
        case .setLimit: ("setting the charge limit", limitControl)
        case .pause, .resume: ("pausing charging", limitControl)
        case .discharge, .stopDischarge: ("discharging", dischargeControl)
        case .topUp(true): ("top up", limitControl)
        case .calibrate(true): ("calibration (discharge to 10% while plugged in)", [.adapterDisable])
        case .preventSleep, .allowSleep: ("sleep control", [.sleepPrevention])
        case .setLED(.some(let c)) where c != .system: ("MagSafe LED control", [.led])
        case .configSet(let key, let value): forSetting(key: key, newValue: value)
        default: nil
        }
    }

    /// Only *enabling* a feature needs hardware support; turning one off is always allowed.
    public static func forSetting(key: String, newValue: String) -> (what: String, needs: [ControlCapability])? {
        let on = ["on", "true", "yes", "1"].contains(newValue.lowercased())
        switch key {
        case "limit": return ("setting the charge limit", limitControl)
        case "heat.enabled" where on: return ("heat protection", [.chargeInhibit])
        case "sailing.enabled" where on: return ("sailing mode", [.chargeInhibit])
        case "sleep.stop-charging" where on: return ("stop charging when sleeping", [.chargeInhibit])
        case "sleep.until-limit" where on: return ("disable sleep until charge limit", [.sleepPrevention])
        case "auto-discharge" where on: return ("automatic discharge", dischargeControl)
        case "led.indicate-limit", "led.blink-on-discharge", "led.mode": return ("MagSafe LED control", [.led])
        default: return nil
        }
    }

    /// nil when allowed; otherwise a human-readable reason.
    public static func check(_ requirement: (what: String, needs: [ControlCapability])?, backend: String, enforces: ControlCapability) -> String? {
        guard let r = requirement else { return nil }
        if enforces.isEmpty {
            return "\(r.what) is not available: the \(backend) backend is read-only on this Mac"
        }
        if r.needs.isEmpty {
            return "\(r.what) is not implemented yet"
        }
        if r.needs.contains(where: { enforces.contains($0) }) { return nil }
        let needed = r.needs.flatMap(\.names).joined(separator: " or ")
        return "\(r.what) is not supported by the \(backend) backend on this Mac (needs \(needed))"
    }
}

public extension ChargeState {
    /// What the Mac is actually doing, from telemetry alone (used when the policy is not being enforced).
    static func observed(from b: BatteryTelemetry) -> ChargeState {
        guard b.externalConnected else { return .unplugged }
        if b.isCharging { return .charging }
        if let a = b.currentA, a < -0.1 { return .discharging }
        if let p = b.batteryPowerW, p < -0.5 { return .discharging }
        return .pause
    }
}
