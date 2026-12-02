import Foundation
import Testing
@testable import VibeChargeCore

// MARK: - Helpers

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func battery(_ pct: Int, plugged: Bool = true, temp: Double? = 30, drawing: Bool = false) -> BatteryTelemetry {
    BatteryTelemetry(percent: pct, isCharging: drawing, externalConnected: plugged,
                     temperatureC: temp, currentA: drawing ? 2.0 : 0.0)
}

private func step(_ engine: inout PolicyEngine, _ s: Settings, _ b: BatteryTelemetry,
                  at date: Date = t0, macOSCalibration: Bool = false, sleepImminent: Bool = false) -> PolicyDecision {
    engine.evaluate(PolicyInput(settings: s, battery: b, now: date,
                                macOSCalibrationActive: macOSCalibration, sleepImminent: sleepImminent))
}

private func settings(_ configure: (inout Settings) -> Void = { _ in }) -> Settings {
    var s = Settings(); configure(&s); return s
}

// MARK: - Charge limit (F01)

@Suite("Charge limit (F01)")
struct ChargeLimitTests {
    @Test func belowLimitCharges() {
        var e = PolicyEngine()
        let d = step(&e, settings(), battery(50))
        #expect(d.state == .charging && !d.chargingInhibited && !d.adapterDisabled)
        #expect(d.targetLimit == 80)
    }

    @Test func atLimitPauses() {
        var e = PolicyEngine()
        let d = step(&e, settings(), battery(80))
        #expect(d.state == .pause && d.chargingInhibited && !d.adapterDisabled)
    }

    @Test func aboveLimitPausesWithoutDischarging() {
        var e = PolicyEngine()
        let d = step(&e, settings(), battery(95))
        #expect(d.state == .pause && d.chargingInhibited && !d.adapterDisabled)
    }

    @Test func unpluggedReleasesEverything() {
        var e = PolicyEngine()
        let d = step(&e, settings(), battery(50, plugged: false))
        #expect(d.state == .unplugged && !d.chargingInhibited && !d.adapterDisabled && !d.preventSleep)
    }
}

// MARK: - Discharge (F02, F03)

@Suite("Discharge (F02/F03)")
struct DischargeTests {
    @Test func manualDischargeRunsUntilLimitThenHolds() throws {
        var e = PolicyEngine()
        let s = settings { $0.limit = 60 }
        try e.requestDischarge(settings: s, battery: battery(90))
        var d = step(&e, s, battery(90))
        #expect(d.state == .discharging && d.adapterDisabled && d.chargingInhibited && d.preventSleep)
        d = step(&e, s, battery(60))
        #expect(d.state == .pause && !d.adapterDisabled && d.chargingInhibited)
        #expect(!e.runtime.dischargeRequested, "discharge turns itself off when complete")
    }

    @Test func dischargeRequiresLimitBelowCurrent() {
        var e = PolicyEngine()
        #expect(throws: PolicyError.precondition("limit must be below the current battery level")) {
            try e.requestDischarge(settings: settings { $0.limit = 80 }, battery: battery(70))
        }
    }

    @Test func dischargeRequiresAdapter() {
        var e = PolicyEngine()
        #expect(throws: PolicyError.self) {
            try e.requestDischarge(settings: settings { $0.limit = 50 }, battery: battery(70, plugged: false))
        }
    }

    @Test func automaticDischargeStartsByItself() {
        var e = PolicyEngine()
        let s = settings { $0.limit = 70; $0.autoDischarge = true }
        #expect(step(&e, s, battery(85)).state == .discharging)
        #expect(step(&e, s, battery(70)).state == .pause)
    }

    @Test func unplugCancelsManualDischarge() throws {
        var e = PolicyEngine()
        let s = settings { $0.limit = 60 }
        try e.requestDischarge(settings: s, battery: battery(90))
        _ = step(&e, s, battery(85, plugged: false))
        #expect(!e.runtime.dischargeRequested)
    }
}

// MARK: - Fail-safe (§8)

@Suite("Fail-safe (§8)")
struct FailSafeTests {
    /// Defence in depth: valid settings (limit ≥ 20, floor ≤ 9) cannot reach this path, so the test bypasses
    /// validation to prove the post-check overrides any adapter-off decision at or below the floor.
    @Test func criticalFloorReenablesAdapter() {
        var e = PolicyEngine()
        let s = settings { $0.limit = 3; $0.safetyCriticalFloor = 5; $0.autoDischarge = true }
        let d = step(&e, s, battery(5))
        #expect(!d.adapterDisabled && !d.chargingInhibited)
        #expect(d.events.contains(.failSafeTriggered))
    }

    @Test func calibrationDischargeTo10IsNotBlockedByFloor() throws {
        var e = PolicyEngine()
        let s = settings { $0.safetyCriticalFloor = 9 }
        try e.startCalibration(macOSCalibrationActive: false)
        e.runtime.calibration = .dischargeTo10
        let d = step(&e, s, battery(11))
        #expect(d.adapterDisabled, "11% is above the floor (9) and above the target (10)")
    }
}

// MARK: - Sailing (F04)

@Suite("Sailing mode (F04)")
struct SailingTests {
    let s = settings { $0.limit = 80; $0.sailingEnabled = true; $0.sailingInterval = 10 }

    @Test func insideRangeDoesNotRecharge() {
        var e = PolicyEngine()
        #expect(step(&e, s, battery(80)).state == .pause)
        let d = step(&e, s, battery(75))
        #expect(d.state == .sailing && d.chargingInhibited)
    }

    @Test func belowLowerBoundRechargesAllTheWayToLimit() {
        var e = PolicyEngine()
        #expect(step(&e, s, battery(69)).state == .charging)
        #expect(step(&e, s, battery(75)).state == .charging, "latched until the limit is reached")
        #expect(step(&e, s, battery(80)).state == .pause)
        #expect(step(&e, s, battery(78)).state == .sailing)
    }

    @Test func topUpSuspendsSailing() throws {
        var e = PolicyEngine()
        try e.startTopUp(battery: battery(75))
        let d = step(&e, s, battery(75))
        #expect(d.state == .topup && !d.chargingInhibited && d.targetLimit == 100)
    }
}

// MARK: - Top Up (F05)

@Suite("Top Up (F05)")
struct TopUpTests {
    @Test func chargesToFullThenEndsOnUnplug() throws {
        var e = PolicyEngine()
        let s = settings()
        try e.startTopUp(battery: battery(80))
        #expect(step(&e, s, battery(90)).state == .topup)
        #expect(step(&e, s, battery(100)).state == .topup, "stays at 100% while plugged")
        _ = step(&e, s, battery(100, plugged: false))
        #expect(!e.runtime.topUpActive)
        #expect(step(&e, s, battery(100)).state == .pause, "previous limit restored")
    }
}

// MARK: - Heat protection (F15)

@Suite("Heat protection (F15)")
struct HeatTests {
    let s = settings { $0.heatEnabled = true; $0.heatMaxTempC = 35 }

    @Test func tripsAboveMaxAndHoldsFiveMinutes() {
        var e = PolicyEngine()
        var d = step(&e, s, battery(50, temp: 36), at: t0)
        #expect(d.state == .heatProtect && d.chargingInhibited)
        d = step(&e, s, battery(50, temp: 30), at: t0 + 120)
        #expect(d.state == .heatProtect, "5-minute countdown even if it cools down")
        d = step(&e, s, battery(50, temp: 30), at: t0 + 301)
        #expect(d.state == .charging)
    }

    @Test func extendsWhileStillHot() {
        var e = PolicyEngine()
        _ = step(&e, s, battery(50, temp: 36), at: t0)
        #expect(step(&e, s, battery(50, temp: 36), at: t0 + 301).state == .heatProtect)
        #expect(step(&e, s, battery(50, temp: 34), at: t0 + 601).state == .charging)
    }

    @Test func resumesForAtLeastFiveMinutes() {
        var e = PolicyEngine()
        _ = step(&e, s, battery(50, temp: 36), at: t0)
        #expect(step(&e, s, battery(50, temp: 34), at: t0 + 301).state == .charging)
        #expect(step(&e, s, battery(50, temp: 36), at: t0 + 400).state == .charging, "minimum resume window")
        #expect(step(&e, s, battery(50, temp: 36), at: t0 + 602).state == .heatProtect)
    }

    @Test func heatOverridesTopUp() throws {
        var e = PolicyEngine()
        try e.startTopUp(battery: battery(80))
        let d = step(&e, s, battery(85, temp: 40))
        #expect(d.state == .heatProtect && d.chargingInhibited)
    }

    @Test func pausedDuringCalibration() throws {
        var e = PolicyEngine()
        try e.startCalibration(macOSCalibrationActive: false)
        let d = step(&e, s, battery(50, temp: 40, drawing: true))
        #expect(d.state == .calibration && !d.chargingInhibited)
    }
}

// MARK: - Calibration (F06, F07)

@Suite("Calibration (F06/F07)")
struct CalibrationTests {
    @Test func fullCycle() throws {
        var e = PolicyEngine()
        let s = settings { $0.limit = 80 }
        try e.startCalibration(macOSCalibrationActive: false)

        var d = step(&e, s, battery(80, drawing: true))
        #expect(d.state == .calibration && !d.chargingInhibited && !d.adapterDisabled && d.preventSleep)
        #expect(e.runtime.calibration == .chargeToFull)

        d = step(&e, s, battery(100, drawing: true))
        #expect(e.runtime.calibration == .chargeToFull, "100% but still drawing charge current")

        d = step(&e, s, battery(100, drawing: false))
        #expect(e.runtime.calibration == .dischargeTo10)
        d = step(&e, s, battery(60))
        #expect(d.adapterDisabled && d.state == .calibration)

        d = step(&e, s, battery(10))
        #expect(e.runtime.calibration == .chargeToFullAgain)
        d = step(&e, s, battery(100, drawing: false))
        #expect(e.runtime.calibration == nil)
        #expect(e.runtime.dischargeRequested, "returns to the charge limit afterwards")
        d = step(&e, s, battery(100))
        #expect(d.state == .discharging)
    }

    @Test func stopCalibration() throws {
        var e = PolicyEngine()
        try e.startCalibration(macOSCalibrationActive: false)
        try e.stopCalibration(macOSCalibrationActive: false)
        #expect(e.runtime.calibration == nil)
    }

    @Test func macOSForcedCalibrationIsHandsOffAndLocks() throws {
        var e = PolicyEngine()
        let s = settings { $0.limit = 80 }
        let d = step(&e, s, battery(90, drawing: true), macOSCalibration: true)
        #expect(d.state == .macosCalibration && !d.chargingInhibited && !d.adapterDisabled)
        #expect(throws: PolicyError.locked) { try e.startCalibration(macOSCalibrationActive: true) }
        #expect(throws: PolicyError.locked) { try e.stopCalibration(macOSCalibrationActive: true) }
    }

    @Test("After macOS calibration: discharge to limit (default)")
    func afterMacOSDischarge() {
        var e = PolicyEngine()
        let s = settings { $0.limit = 80 }
        _ = step(&e, s, battery(100, drawing: true), macOSCalibration: true)
        let d = step(&e, s, battery(100), macOSCalibration: false)
        #expect(d.state == .discharging)
    }

    @Test("After macOS calibration: continue AlDente-style calibration")
    func afterMacOSContinue() {
        var e = PolicyEngine()
        let s = settings { $0.limit = 80; $0.calibrationAfterMacOS = .continueCalibration }
        _ = step(&e, s, battery(100, drawing: true), macOSCalibration: true)
        _ = step(&e, s, battery(100), macOSCalibration: false)
        #expect(e.runtime.calibration == .dischargeTo10)
    }
}

// MARK: - Sleep (F11, F12, F14)

@Suite("Sleep behaviour (F11/F12/F14)")
struct SleepTests {
    @Test func stopChargingWhenSleeping() {
        var e = PolicyEngine()
        let s = settings { $0.sleepStopCharging = true }
        let d = step(&e, s, battery(50), sleepImminent: true)
        #expect(d.chargingInhibited)
    }

    @Test func disableSleepUntilLimit() {
        var e = PolicyEngine()
        let s = settings { $0.sleepUntilLimit = true }
        #expect(step(&e, s, battery(50)).preventSleep)
        #expect(!step(&e, s, battery(80)).preventSleep)
        #expect(!step(&e, s, battery(50, plugged: false)).preventSleep)
    }

    @Test func manualSleepControlExpiresAndRespectsReenableAt() {
        var e = PolicyEngine()
        let s = settings { $0.sleepReenableAt = 20 }
        e.preventSleep(until: t0 + 3600)
        #expect(step(&e, s, battery(50), at: t0).preventSleep)
        #expect(!step(&e, s, battery(50), at: t0 + 3601).preventSleep)
        e.preventSleep(until: nil) // indefinitely
        #expect(step(&e, s, battery(50, plugged: false)).preventSleep)
        #expect(!step(&e, s, battery(19, plugged: false)).preventSleep, "re-enabled at 20%")
        #expect(e.runtime.sleepPreventUntil == nil && !e.runtime.sleepPreventForever)
    }

    @Test func reenableWhenUnplugged() {
        var e = PolicyEngine()
        let s = settings { $0.sleepReenableWhenUnplugged = true }
        e.preventSleep(until: nil)
        #expect(!step(&e, s, battery(50, plugged: false)).preventSleep)
    }
}

// MARK: - Pause / resume

@Suite("Pause/resume")
struct PauseTests {
    @Test func pauseSetsLimitToCurrent() {
        var s = settings { $0.limit = 80 }
        let previous = PolicyEngine.pause(settings: &s, battery: battery(63))
        #expect(s.limit == 63 && previous == 80)
    }
}

// MARK: - State enum (PID §6.3)

@Test("State raw values match the CLI/Shortcuts contract")
func stateRawValues() {
    #expect(ChargeState.allCases.map(\.rawValue) == [
        "charging", "pause", "sailing", "discharging", "topup", "heatProtect",
        "calibration", "macosCalibration", "unplugged", "exit",
    ])
}

@Suite("Observed state")
struct ObservedStateTests {
    @Test func observed() {
        #expect(ChargeState.observed(from: BatteryTelemetry(percent: 50, isCharging: false, externalConnected: false)) == .unplugged)
        #expect(ChargeState.observed(from: BatteryTelemetry(percent: 50, isCharging: true, externalConnected: true)) == .charging)
        #expect(ChargeState.observed(from: BatteryTelemetry(percent: 99, isCharging: false, externalConnected: true, currentA: -0.163, batteryPowerW: -2.08)) == .discharging)
        #expect(ChargeState.observed(from: BatteryTelemetry(percent: 80, isCharging: false, externalConnected: true, currentA: 0)) == .pause)
    }
}
