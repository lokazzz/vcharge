import Foundation
import VibeChargeCore

/// What the probe found on this Mac (read-only).
public struct HardwareProbe: Sendable, Equatable {
    /// macOS native charge limit (PowerUI MCL) is available. Its setter is verified (spike E1).
    public var nativeLimit: Bool
    public var smcKeys: SMCKeyProfile
    public var isIntel: Bool
    /// The AppleSMC service could be opened.
    public var smcAvailable: Bool

    public init(nativeLimit: Bool, smcKeys: SMCKeyProfile, isIntel: Bool, smcAvailable: Bool = true) {
        self.nativeLimit = nativeLimit; self.smcKeys = smcKeys; self.isIntel = isIntel; self.smcAvailable = smcAvailable
    }
}

/// The backend the factory chooses for a probe.
public struct HardwarePlan: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case intelBCLM = "intel-bclm"
        case nativePlusSMC = "native-mcl+smc"
        case native = "native-mcl"
        case smc
        case readOnly = "read-only"
    }

    public var kind: Kind
    /// What the backend can enforce when writes are enabled.
    public var available: ControlCapability
    /// What it enforces with the requested `writesEnabled` (empty when writes are disabled).
    public var enforces: ControlCapability
    public var limitCapabilityIsContinuous: Bool
}

/// Chooses the best backend by probing capabilities at runtime (PID §7.2), never from a model list.
///
/// Preference: Intel with `BCLM` → `IntelBCLMBackend`; native limit (+ SMC keys) → `CompositeBackend`
/// (or `NativeLimitBackend` alone when no SMC control key exists); no native limit but SMC control keys →
/// `SMCChargeBackend`; nothing → `ReadOnlyBackend`. With `writesEnabled == false` the chosen backend is
/// built read-only (`enforces == []`), so status still reports the backend and the native limit.
public enum HardwareFactory {
    public static func plan(_ p: HardwareProbe, writesEnabled: Bool) -> HardwarePlan {
        let smcCaps = p.smcAvailable ? p.smcKeys.smcCapabilities : []
        let kind: HardwarePlan.Kind
        var available: ControlCapability
        var continuous = true
        if p.isIntel && p.smcAvailable && p.smcKeys.bclm {
            kind = .intelBCLM
            available = [.targetLimit]
            if p.smcKeys.ch0i { available.insert(.adapterDisable) }
        } else if p.nativeLimit && !smcCaps.isEmpty {
            kind = .nativePlusSMC
            available = smcCaps.union(.targetLimit)
            continuous = smcCaps.contains(.chargeInhibit)
        } else if p.nativeLimit {
            kind = .native
            available = [.targetLimit]
            continuous = false
        } else if !smcCaps.isEmpty {
            kind = .smc
            available = smcCaps
        } else {
            kind = .readOnly
            available = []
        }
        return HardwarePlan(kind: kind, available: available, enforces: writesEnabled ? available : [],
                            limitCapabilityIsContinuous: continuous)
    }

    /// Read-only probe of this Mac.
    public static func probe() -> HardwareProbe {
        let smc = try? SMC()
        return probe(smc: smc, nativeLimit: NativeChargeLimit()?.isSupported ?? false)
    }

    static func probe(smc: (any SMCAccess)?, nativeLimit: Bool) -> HardwareProbe {
        #if arch(x86_64)
        let intel = true
        #else
        let intel = false
        #endif
        return HardwareProbe(nativeLimit: nativeLimit, smcKeys: smc.map { SMCKeyProfile.probe($0) } ?? SMCKeyProfile(),
                             isIntel: intel, smcAvailable: smc != nil)
    }

    /// Builds the best backend for this Mac. Never writes: writes happen only in `apply`/`restoreDefaults`,
    /// and SMC writes additionally need `SMCWriteGate` (opened by the daemon only).
    ///
    /// - Parameters:
    ///   - writesEnabled: allow the verified native limit setter (spike E1).
    ///   - smcWritesEnabled: additionally allow SMC writes (adapter-disable, inhibit, LED, Intel BCLM). These are
    ///     sourced from other projects but NOT verified on our reference hardware (spike E2/E3), so they need a
    ///     separate, explicit opt-in. Ignored unless `writesEnabled`.
    public static func make(writesEnabled: Bool, smcWritesEnabled: Bool = false) -> any ChargeHardware {
        let smc = try? SMC()
        let smcWrites = writesEnabled && smcWritesEnabled
        let native = NativeLimitBackend(writesEnabled: writesEnabled, smc: smc)
        let p = probe(smc: smc, nativeLimit: native != nil)
        switch plan(p, writesEnabled: writesEnabled).kind {
        case .intelBCLM:
            if let smc, let intel = IntelBCLMBackend(smc: smc, writesEnabled: smcWrites) { return intel }
        case .nativePlusSMC:
            if let native, let smc {
                if !smcWrites { return native } // read-only SMC side would add nothing; keep the verified path alone
                return CompositeBackend(limit: native, smc: SMCChargeBackend(smc: smc, writesEnabled: smcWrites, profile: p.smcKeys))
            }
        case .native:
            if let native { return native }
        case .smc:
            if let smc { return SMCChargeBackend(smc: smc, writesEnabled: smcWrites, profile: p.smcKeys) }
        case .readOnly:
            break
        }
        return ReadOnlyBackend()
    }
}
