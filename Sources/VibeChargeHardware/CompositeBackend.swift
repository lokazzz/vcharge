import Foundation
import VibeChargeCore

/// Combines a limit backend (the macOS native limit: target state of charge) with an SMC backend
/// (charge inhibit, adapter disable, LED).
///
/// - `enforces` is the union of both children.
/// - `apply` routes each output to the child that owns it: `targetLimit` to the limit backend; `chargingInhibited`,
///   `adapterDisabled` and `led` to the SMC backend. The other outputs are neutralised in each child's copy.
/// - When the SMC child can inhibit charging, the exact limit is held by the inhibit, so the native target is
///   rounded **up** to the next supported step (it must never stop charging below the limit), and
///   `limitCapability` is `.continuous`. Otherwise the native backend's own quantisation and steps apply.
/// - Telemetry, macOS calibration and `hardwareLimit` come from the limit backend.
/// - `restoreDefaults` restores the SMC child first (adapter back on), then the limit child; both always run.
public struct CompositeBackend: ChargeHardware {
    public let limitBackend: any ChargeHardware
    public let smcBackend: any ChargeHardware

    public init(limit: any ChargeHardware, smc: any ChargeHardware) {
        self.limitBackend = limit
        self.smcBackend = smc
    }

    public var backendName: String { "\(limitBackend.backendName)+\(smcBackend.backendName)" }
    public var enforces: ControlCapability { limitBackend.enforces.union(smcBackend.enforces) }

    private var smcHoldsLimit: Bool { smcBackend.enforces.contains(.chargeInhibit) }

    public var limitCapability: Settings.LimitCapability {
        smcHoldsLimit ? .continuous : limitBackend.limitCapability
    }

    /// The decision each child receives.
    public func routed(_ decision: PolicyDecision) -> (limit: PolicyDecision, smc: PolicyDecision) {
        var forLimit = decision
        forLimit.chargingInhibited = false
        forLimit.adapterDisabled = false
        forLimit.led = .system
        if smcHoldsLimit, case .nativeSteps(let steps) = limitBackend.limitCapability {
            forLimit.targetLimit = NativeLimitBackend.quantiseUp(decision.targetLimit, steps: steps)
        }
        // The SMC child ignores `targetLimit`; it receives the decision unchanged.
        return (forLimit, decision)
    }

    public func readTelemetry() async throws -> BatteryTelemetry { try await limitBackend.readTelemetry() }
    public func isMacOSCalibrationActive() async -> Bool { await limitBackend.isMacOSCalibrationActive() }
    public func hardwareLimit() async -> Int? { await limitBackend.hardwareLimit() }

    public func apply(_ decision: PolicyDecision) async throws {
        let r = routed(decision)
        var firstError: Error?
        do { try await smcBackend.apply(r.smc) } catch { firstError = error }
        do { try await limitBackend.apply(r.limit) } catch { firstError = firstError ?? error }
        if let firstError { throw firstError }
    }

    public func restoreDefaults() async throws {
        var firstError: Error?
        do { try await smcBackend.restoreDefaults() } catch { firstError = error }
        do { try await limitBackend.restoreDefaults() } catch { firstError = firstError ?? error }
        if let firstError { throw firstError }
    }

    public func factoryReset() async throws {
        var firstError: Error?
        do { try await smcBackend.factoryReset() } catch { firstError = error }
        do { try await limitBackend.factoryReset() } catch { firstError = firstError ?? error }
        if let firstError { throw firstError }
    }

    public func warnings() async -> [String] {
        var seen = Set<String>()
        return (await limitBackend.warnings() + smcBackend.warnings()).filter { seen.insert($0).inserted }
    }
}
