import Foundation
import VibeChargeCore

/// Intel MacBook backend (F24): the charge limit is written to the SMC firmware key `BCLM` (`ui8`, percent).
///
/// `BCLM` is persistent by design: it survives sleep, power-off and Boot Camp. Therefore, following PID §8.1,
/// `restoreDefaults()` (called on every daemon exit and after apply failures) does **not** reset it unless
/// `resetsLimitOnRestore` is set; the uninstaller calls `resetFirmwareLimit()` instead (PID §8.4).
/// The adapter-disable key `CH0I` (01/00), when present, provides Discharge and is always restored.
///
/// Not verified on hardware (no Intel machine in Phase 0, spike S4).
public actor IntelBCLMBackend: ChargeHardware {
    public nonisolated let backendName = "intel-bclm"
    public nonisolated let limitCapability: Settings.LimitCapability = .continuous
    public nonisolated let enforces: ControlCapability
    public nonisolated let available: ControlCapability
    /// The limit lives in firmware and outlives the daemon.
    public nonisolated let persistsLimit = true
    public nonisolated let resetsLimitOnRestore: Bool
    /// Range accepted by common BCLM tools; requested targets are clamped into it.
    public static let bclmRange = 20...100

    private let smc: any SMCAccess
    private let hasAdapterKey: Bool
    private let telemetry: @Sendable () throws -> BatteryTelemetry

    /// Returns nil when `BCLM` does not exist.
    public init?(smc: any SMCAccess, writesEnabled: Bool, resetsLimitOnRestore: Bool = false,
                 telemetry: (@Sendable () throws -> BatteryTelemetry)? = nil) {
        guard smc.exists(SMCKeyProfile.Keys.bclm) else { return nil }
        self.smc = smc
        self.hasAdapterKey = smc.exists(SMCKeyProfile.Keys.ch0i)
        var caps: ControlCapability = [.targetLimit]
        if hasAdapterKey { caps.insert(.adapterDisable) }
        self.available = caps
        self.enforces = writesEnabled ? caps : []
        self.resetsLimitOnRestore = resetsLimitOnRestore
        self.telemetry = telemetry ?? { try BatteryTelemetryReader().read() }
    }

    public static func bclmValue(for target: Int) -> UInt8 {
        UInt8(min(bclmRange.upperBound, max(bclmRange.lowerBound, target)))
    }

    /// Ordered writes for a decision (before idempotency filtering). Adapter re-enable goes first;
    /// when disabling the adapter, the limit is written first.
    public nonisolated func steps(for decision: PolicyDecision) -> [SMCWriteStep] {
        var limit: [SMCWriteStep] = []
        var adapter: [SMCWriteStep] = []
        if enforces.contains(.targetLimit) {
            limit = [SMCWriteStep(SMCKeyProfile.Keys.bclm, [Self.bclmValue(for: decision.targetLimit)])]
        }
        if enforces.contains(.adapterDisable) {
            adapter = SMCKeyProfile.adapterWrites(.ch0i, disabled: decision.adapterDisabled)
        }
        return decision.adapterDisabled ? limit + adapter : adapter + limit
    }

    public func readTelemetry() async throws -> BatteryTelemetry {
        var t = try telemetry()
        if t.temperatureC == nil { t.temperatureC = SMCTemperature.batteryCelsius(smc) }
        return t
    }

    public func isMacOSCalibrationActive() async -> Bool { false }

    public func hardwareLimit() async -> Int? {
        guard let v = try? smc.read(SMCKeyProfile.Keys.bclm), let b = v.bytes.first else { return nil }
        return Int(b)
    }

    public func apply(_ decision: PolicyDecision) async throws {
        guard !enforces.isEmpty else { return }
        for step in steps(for: decision) { try SMCWriter.ensure(step, on: smc) }
    }

    public func restoreDefaults() async throws {
        guard !enforces.isEmpty else { return }
        var errors: [String] = []
        if enforces.contains(.adapterDisable) {
            for step in SMCKeyProfile.adapterWrites(.ch0i, disabled: false) {
                do { try SMCWriter.ensure(step, on: smc, force: true) } catch { errors.append("\(step.key.name): \(error)") }
            }
        }
        if resetsLimitOnRestore {
            do { try resetFirmwareLimit() } catch { errors.append("BCLM: \(error)") }
        }
        if !errors.isEmpty { throw SMCBackendError.restoreFailed(errors) }
    }

    /// Uninstall: restore the adapter and set `BCLM` back to 100 (PID §8.4).
    public func factoryReset() async throws {
        var errors: [String] = []
        do { try await restoreDefaults() } catch { errors.append("\(error)") }
        if !resetsLimitOnRestore { do { try resetFirmwareLimit() } catch { errors.append("BCLM: \(error)") } }
        if !errors.isEmpty { throw SMCBackendError.restoreFailed(errors) }
    }

    /// Sets `BCLM` back to 100 (uninstaller, PID §8.4).
    public func resetFirmwareLimit() throws {
        guard enforces.contains(.targetLimit) else { return }
        try SMCWriter.ensure(SMCWriteStep(SMCKeyProfile.Keys.bclm, [100]), on: smc, force: true)
    }

    public func warnings() async -> [String] {
        var w = ["the Intel firmware limit uses the hardware percentage, so it can differ from the macOS % by a few points"]
        if !hasAdapterKey { w.append("no adapter-disable key (CH0I) on this Mac: discharge while plugged in is unavailable") }
        return w
    }
}
