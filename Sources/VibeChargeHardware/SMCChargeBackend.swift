import Foundation
import VibeChargeCore

/// Apple silicon SMC backend: charge inhibit, adapter disable and the MagSafe LED (PID §7.2 S1–S3).
///
/// Capabilities come from probing which keys exist (`SMCKeyProfile`), never from a model list. On the
/// reference machine (M4, macOS 27.0.1) only `CHIE` and `ACLC` exist, so this backend offers adapter-disable
/// and LED but **not** charge-inhibit; the limit itself then comes from the native limit (`CompositeBackend`).
///
/// Mapping of a `PolicyDecision` (outputs this backend does not own are ignored):
/// - `adapterDisabled` → adapter key (`CHIE` 08/00, else `CH0J`/`CH0I` 01/00)
/// - `chargingInhibited` → `CHTE` 01000000/00000000, else `CH0B`+`CH0C` 02/00
/// - `led` → `ACLC` (see `SMCKeyProfile.ledByte`)
///
/// Writes are idempotent: each key is compared with its current SMC value (so the backend also reconciles
/// after a restart or sleep), written only when different, then read back. A charging-key mismatch throws.
/// An LED mismatch is reported through `warnings()` instead: throwing would make the daemon restore defaults
/// and cut a discharge short for a cosmetic output.
///
/// Write order is chosen so the battery is never left without a charging path: when the adapter is being
/// re-enabled it is written first; when it is being disabled, the inhibit is written first. The LED is last.
///
/// All writes go through `SMCAccess.write`; the real `SMC` refuses them unless `SMCWriteGate` is open (daemon only).
public actor SMCChargeBackend: ChargeHardware {
    public nonisolated let backendName = "smc"
    /// The SMC path is not quantised: any limit is held by toggling the inhibit.
    public nonisolated let limitCapability: Settings.LimitCapability = .continuous
    public nonisolated let enforces: ControlCapability
    /// What the keys would allow if writes were enabled.
    public nonisolated let available: ControlCapability
    public nonisolated let profile: SMCKeyProfile

    private let smc: any SMCAccess
    private let telemetry: @Sendable () throws -> BatteryTelemetry
    /// True while the LED shows a colour we chose (so `.system` must hand it back with `00`).
    private var ledOwned = false
    private var ledWarning: String?

    /// - Parameters:
    ///   - profile: probed from `smc` when nil.
    ///   - telemetry: battery reader; defaults to IOKit `AppleSmartBattery`.
    public init(smc: any SMCAccess, writesEnabled: Bool, profile: SMCKeyProfile? = nil,
                telemetry: (@Sendable () throws -> BatteryTelemetry)? = nil) {
        let p = profile ?? SMCKeyProfile.probe(smc)
        self.smc = smc
        self.profile = p
        self.available = p.smcCapabilities
        self.enforces = writesEnabled ? p.smcCapabilities : []
        self.telemetry = telemetry ?? { try BatteryTelemetryReader().read() }
    }

    // MARK: Pure mapping

    /// Ordered charging-key writes (adapter and inhibit) for a decision, before idempotency filtering.
    public nonisolated func chargingSteps(for decision: PolicyDecision) -> [SMCWriteStep] {
        var adapter: [SMCWriteStep] = []
        var inhibit: [SMCWriteStep] = []
        if enforces.contains(.adapterDisable), let m = profile.adapter {
            adapter = SMCKeyProfile.adapterWrites(m, disabled: decision.adapterDisabled)
        }
        if enforces.contains(.chargeInhibit), let m = profile.inhibit {
            inhibit = SMCKeyProfile.inhibitWrites(m, on: decision.chargingInhibited)
        }
        return decision.adapterDisabled ? inhibit + adapter : adapter + inhibit
    }

    /// Writes that hand everything back to macOS, in safety order: adapter on, inhibit off, LED to system.
    public nonisolated func restoreSteps() -> [SMCWriteStep] {
        var steps: [SMCWriteStep] = []
        if enforces.contains(.adapterDisable), let m = profile.adapter { steps += SMCKeyProfile.adapterWrites(m, disabled: false) }
        if enforces.contains(.chargeInhibit), let m = profile.inhibit { steps += SMCKeyProfile.inhibitWrites(m, on: false) }
        if enforces.contains(.led) { steps.append(SMCWriteStep(SMCKeyProfile.Keys.aclc, [SMCKeyProfile.ledByte(.system)])) }
        return steps
    }

    // MARK: ChargeHardware

    public func readTelemetry() async throws -> BatteryTelemetry {
        var t = try telemetry()
        if t.temperatureC == nil { t.temperatureC = SMCTemperature.batteryCelsius(smc) }
        return t
    }

    /// The SMC path is used where the native limit is absent, so there is no macOS limit to be overridden.
    public func isMacOSCalibrationActive() async -> Bool { false }
    public func hardwareLimit() async -> Int? { nil }

    public func apply(_ decision: PolicyDecision) async throws {
        guard !enforces.isEmpty else { return }
        for step in chargingSteps(for: decision) {
            try SMCWriter.ensure(step, on: smc)
        }
        applyLED(decision.led)
    }

    private func applyLED(_ color: LEDColor) {
        guard enforces.contains(.led) else { return }
        // `.system` is written only to hand back an LED we own: macOS updates ACLC itself, so comparing a
        // system-driven value with 00 on every tick would fight it.
        if color == .system && !ledOwned { return }
        let step = SMCWriteStep(SMCKeyProfile.Keys.aclc, [SMCKeyProfile.ledByte(color)])
        do {
            try SMCWriter.ensure(step, on: smc)
            ledWarning = nil
        } catch {
            ledWarning = "MagSafe LED: \(error)"
        }
        ledOwned = color != .system
    }

    public func restoreDefaults() async throws {
        guard !enforces.isEmpty else { return }
        var errors: [String] = []
        for step in restoreSteps() {
            do { try SMCWriter.ensure(step, on: smc, force: true) } catch { errors.append("\(step.key.name): \(error)") }
        }
        ledOwned = false
        if !errors.isEmpty { throw SMCBackendError.restoreFailed(errors) }
    }

    public func warnings() async -> [String] {
        var w: [String] = []
        if !available.contains(.chargeInhibit) {
            w.append("no SMC charge-inhibit key on this firmware (CHTE, CH0B/CH0C absent): sailing, heat protection and stop-charging-when-sleeping are unavailable")
        }
        if let ledWarning { w.append(ledWarning) }
        return w
    }
}
