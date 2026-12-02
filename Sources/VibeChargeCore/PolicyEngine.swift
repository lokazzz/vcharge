import Foundation

/// Published state (PID §6.3). A superset of the Shortcuts "Get State" values.
public enum ChargeState: String, Codable, Sendable, CaseIterable {
    case charging, pause, sailing, discharging, topup, heatProtect, calibration, macosCalibration, unplugged, exit
}

public enum CalibrationPhase: String, Codable, Sendable, Equatable {
    case chargeToFull, dischargeTo10, chargeToFullAgain
    /// Discharge target of phase 2 (PID F06). The critical floor must stay below this.
    public static let dischargeTarget = 10
}

public enum LEDColor: String, Codable, Sendable, Equatable { case system, green, orange, orangeBlink = "orange-blink", off }

public enum PolicyEvent: String, Codable, Sendable, Equatable {
    case failSafeTriggered, dischargeCompleted, calibrationPhaseChanged, calibrationCompleted
    case heatProtectionTripped, heatProtectionReleased, macOSCalibrationStarted, macOSCalibrationEnded, topUpEnded
}

public enum PolicyError: Error, Equatable, CustomStringConvertible {
    case precondition(String)
    case locked
    public var description: String {
        switch self {
        case .precondition(let m): m
        case .locked: "locked while macOS is forcing a battery calibration"
        }
    }
}

public struct PolicyInput: Sendable {
    public var settings: Settings
    public var battery: BatteryTelemetry
    public var now: Date
    public var macOSCalibrationActive: Bool
    public var sleepImminent: Bool

    public init(settings: Settings, battery: BatteryTelemetry, now: Date, macOSCalibrationActive: Bool = false, sleepImminent: Bool = false) {
        self.settings = settings; self.battery = battery; self.now = now
        self.macOSCalibrationActive = macOSCalibrationActive; self.sleepImminent = sleepImminent
    }
}

/// What the hardware layer should enforce. Backends translate this into SMC writes or native-limit calls.
public struct PolicyDecision: Equatable, Sendable {
    public var state: ChargeState
    public var chargingInhibited: Bool
    public var adapterDisabled: Bool
    public var preventSleep: Bool
    /// Target state of charge for backends that work with a limit rather than an inhibit switch (native MCL).
    public var targetLimit: Int
    public var led: LEDColor
    public var events: [PolicyEvent]

    public init(state: ChargeState, chargingInhibited: Bool, adapterDisabled: Bool, preventSleep: Bool,
                targetLimit: Int, led: LEDColor, events: [PolicyEvent] = []) {
        self.state = state; self.chargingInhibited = chargingInhibited; self.adapterDisabled = adapterDisabled
        self.preventSleep = preventSleep; self.targetLimit = targetLimit; self.led = led; self.events = events
    }
}

/// Mutable runtime state that survives between evaluations (not persisted in settings).
public struct PolicyRuntime: Equatable, Sendable, Codable {
    public var dischargeRequested = false
    public var topUpActive = false
    public var calibration: CalibrationPhase?
    public var sailingRecharging = false
    public var heatTrippedUntil: Date?
    public var heatCooldownUntil: Date?
    public var macOSCalibrationWasActive = false
    public var sleepPreventUntil: Date?
    public var sleepPreventForever = false
    /// Manual MagSafe LED colour (`vcharge led set`, Shortcuts). nil = automatic.
    public var ledOverride: LEDColor?
    public init() {}
}

/// Pure decision logic (PID §7.3). Priority, highest first:
/// fail-safe → macOS calibration → Calibration → Heat Protection → Top Up → Discharge → Sleep rules → Sailing → Limit.
public struct PolicyEngine: Sendable {
    public var runtime = PolicyRuntime()
    public static let heatWindow: TimeInterval = 5 * 60

    public init(runtime: PolicyRuntime = PolicyRuntime()) { self.runtime = runtime }

    // MARK: Commands

    public mutating func requestDischarge(settings: Settings, battery: BatteryTelemetry) throws {
        guard battery.externalConnected else { throw PolicyError.precondition("the power adapter is not connected") }
        guard settings.limit < battery.percent else { throw PolicyError.precondition("limit must be below the current battery level") }
        runtime.dischargeRequested = true
    }

    public mutating func stopDischarge() { runtime.dischargeRequested = false }

    public mutating func startTopUp(battery: BatteryTelemetry) throws {
        guard battery.externalConnected else { throw PolicyError.precondition("the power adapter is not connected") }
        runtime.topUpActive = true
    }

    public mutating func stopTopUp() { runtime.topUpActive = false }

    public mutating func startCalibration(macOSCalibrationActive: Bool) throws {
        guard !macOSCalibrationActive else { throw PolicyError.locked }
        runtime.calibration = .chargeToFull
        runtime.dischargeRequested = false
    }

    public mutating func stopCalibration(macOSCalibrationActive: Bool) throws {
        guard !macOSCalibrationActive else { throw PolicyError.locked }
        runtime.calibration = nil
    }

    /// `until == nil` prevents sleep indefinitely.
    public mutating func preventSleep(until: Date?) {
        runtime.sleepPreventUntil = until
        runtime.sleepPreventForever = (until == nil)
    }

    public mutating func allowSleep() {
        runtime.sleepPreventUntil = nil
        runtime.sleepPreventForever = false
    }

    /// Manual MagSafe LED colour; nil returns to automatic. `led.mode = always-off` still wins.
    public mutating func setLEDOverride(_ color: LEDColor?) {
        runtime.ledOverride = (color == .system) ? nil : color
    }

    /// "Pause Charging": limit := current %. Returns the previous limit so `resume` can restore it.
    @discardableResult
    public static func pause(settings: inout Settings, battery: BatteryTelemetry) -> Int {
        let previous = settings.limit
        settings.limit = max(1, min(100, battery.percent))
        return previous
    }

    // MARK: Evaluation

    public mutating func evaluate(_ input: PolicyInput) -> PolicyDecision {
        var d = evaluateRules(input)
        // 1. Fail-safe (PID §8.3), applied after every rule so no path can bypass it:
        //    never keep the adapter disabled at or below the critical floor.
        if d.adapterDisabled && input.battery.percent <= input.settings.safetyCriticalFloor {
            runtime.dischargeRequested = false
            if runtime.calibration == .dischargeTo10 { runtime.calibration = .chargeToFullAgain }
            d.adapterDisabled = false
            d.chargingInhibited = false
            d.state = .charging
            d.events.append(.failSafeTriggered)
        }
        return d
    }

    private mutating func evaluateRules(_ input: PolicyInput) -> PolicyDecision {
        let s = input.settings, b = input.battery, now = input.now
        var events: [PolicyEvent] = []
        let plugged = b.externalConnected
        let pct = b.percent

        // Unplugging ends one-shot modes.
        if !plugged {
            if runtime.topUpActive { runtime.topUpActive = false; events.append(.topUpEnded) }
            runtime.dischargeRequested = false
        }

        // macOS-forced calibration transitions (F07).
        if input.macOSCalibrationActive && !runtime.macOSCalibrationWasActive {
            runtime.macOSCalibrationWasActive = true
            events.append(.macOSCalibrationStarted)
        } else if !input.macOSCalibrationActive && runtime.macOSCalibrationWasActive {
            runtime.macOSCalibrationWasActive = false
            events.append(.macOSCalibrationEnded)
            switch s.calibrationAfterMacOS {
            case .dischargeToLimit: runtime.dischargeRequested = true
            case .continueCalibration: runtime.calibration = .dischargeTo10
            }
        }

        let preventSleep = sleepPrevention(s, b, now)

        func decide(_ state: ChargeState, inhibit: Bool, adapterOff: Bool = false, target: Int? = nil, keepAwake: Bool = false) -> PolicyDecision {
            PolicyDecision(state: state, chargingInhibited: inhibit, adapterDisabled: adapterOff,
                           preventSleep: preventSleep || keepAwake, targetLimit: target ?? s.limit,
                           led: led(s, state: state, pct: pct, inhibit: inhibit, adapterOff: adapterOff, plugged: plugged),
                           events: events)
        }

        guard plugged else { return decide(.unplugged, inhibit: false) }

        // 2. macOS-forced calibration: hands off.
        if input.macOSCalibrationActive { return decide(.macosCalibration, inhibit: false, target: 100) }

        // 3. Calibration Mode (F06).
        if let phase = runtime.calibration {
            switch phase {
            case .chargeToFull, .chargeToFullAgain:
                if pct >= 100 && !b.isDrawingChargeCurrent {
                    if phase == .chargeToFull {
                        runtime.calibration = .dischargeTo10
                        events.append(.calibrationPhaseChanged)
                    } else {
                        runtime.calibration = nil
                        runtime.dischargeRequested = true // return to the charge limit
                        events.append(.calibrationCompleted)
                    }
                } else {
                    return decide(.calibration, inhibit: false, target: 100, keepAwake: true)
                }
            case .dischargeTo10:
                break
            }
            if runtime.calibration == .dischargeTo10 {
                if pct <= CalibrationPhase.dischargeTarget {
                    runtime.calibration = .chargeToFullAgain
                    events.append(.calibrationPhaseChanged)
                    return decide(.calibration, inhibit: false, target: 100, keepAwake: true)
                }
                return decide(.calibration, inhibit: true, adapterOff: true, target: CalibrationPhase.dischargeTarget, keepAwake: true)
            }
        }

        let wantsDischarge = (runtime.dischargeRequested || s.autoDischarge) && pct > s.limit

        // 4. Heat Protection (F15).
        if s.heatEnabled, heatBlocksCharging(temp: b.temperatureC, max: Double(s.heatMaxTempC), now: now, events: &events) {
            if wantsDischarge { return decide(.discharging, inhibit: true, adapterOff: true, keepAwake: true) }
            return decide(.heatProtect, inhibit: true)
        }

        // 5. Top Up (F05).
        if runtime.topUpActive { return decide(.topup, inhibit: false, target: 100) }

        // 6. Discharge (F02/F03).
        if wantsDischarge { return decide(.discharging, inhibit: true, adapterOff: true, keepAwake: true) }
        if runtime.dischargeRequested && pct <= s.limit {
            runtime.dischargeRequested = false
            events.append(.dischargeCompleted)
        }

        // 7. Sleep rules (F12).
        if input.sleepImminent && s.sleepStopCharging {
            return decide(.pause, inhibit: true)
        }

        // 8. Sailing (F04) and 9. Limit (F01).
        if pct >= s.limit {
            runtime.sailingRecharging = false
            return decide(.pause, inhibit: true)
        }
        if s.sailingEnabled {
            let lower = s.limit - s.sailingInterval
            if pct < lower { runtime.sailingRecharging = true }
            if !runtime.sailingRecharging { return decide(.sailing, inhibit: true) }
        }
        return decide(.charging, inhibit: false)
    }

    // MARK: Rule helpers

    /// Heat hysteresis: trip → hold ≥ 5 min (extend while hot) → resume for ≥ 5 min before tripping again.
    private mutating func heatBlocksCharging(temp: Double?, max: Double, now: Date, events: inout [PolicyEvent]) -> Bool {
        if let until = runtime.heatTrippedUntil {
            if now < until { return true }
            if let t = temp, t > max {
                runtime.heatTrippedUntil = now + Self.heatWindow
                return true
            }
            runtime.heatTrippedUntil = nil
            runtime.heatCooldownUntil = now + Self.heatWindow
            events.append(.heatProtectionReleased)
            return false
        }
        if let cooldown = runtime.heatCooldownUntil, now < cooldown { return false }
        runtime.heatCooldownUntil = nil
        if let t = temp, t > max {
            runtime.heatTrippedUntil = now + Self.heatWindow
            events.append(.heatProtectionTripped)
            return true
        }
        return false
    }

    private mutating func sleepPrevention(_ s: Settings, _ b: BatteryTelemetry, _ now: Date) -> Bool {
        // Manual Sleep Control (F14).
        var manual = false
        if runtime.sleepPreventForever || runtime.sleepPreventUntil != nil {
            let expired = runtime.sleepPreventUntil.map { now >= $0 } ?? false
            let lowBattery = !b.externalConnected && b.percent <= s.sleepReenableAt
            let unplugRule = !b.externalConnected && s.sleepReenableWhenUnplugged
            if expired || lowBattery || unplugRule { allowSleep() } else { manual = true }
        }
        // Disable Sleep until Charge Limit (F11).
        let untilLimit = s.sleepUntilLimit && b.externalConnected && b.percent < s.limit
        return manual || untilLimit
    }

    private func led(_ s: Settings, state: ChargeState, pct: Int, inhibit: Bool, adapterOff: Bool, plugged: Bool) -> LEDColor {
        guard plugged else { return .system }
        if s.ledMode == .alwaysOff { return .off }
        if let override = runtime.ledOverride { return override }
        guard s.ledIndicateLimit else { return .system }
        switch state {
        case .discharging: return s.ledBlinkOnDischarge ? .orangeBlink : .orange
        case .pause, .sailing: return pct >= s.limit || state == .sailing ? .green : .orange
        case .topup: return pct >= 100 ? .green : .orange
        case .heatProtect, .charging, .calibration: return adapterOff && s.ledBlinkOnDischarge ? .orangeBlink : .orange
        case .macosCalibration, .unplugged, .exit: return .system
        }
    }
}
