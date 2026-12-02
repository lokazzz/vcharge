import Foundation
import VibeChargeCore
import VibeChargeHardware

/// `--capabilities`: prints what `HardwareFactory` would choose on this Mac (read-only: nothing is applied,
/// the backend is built with writes disabled and SMCWriteGate stays closed).
func printCapabilities() async {
    let probe = HardwareFactory.probe()
    let plan = HardwareFactory.plan(probe, writesEnabled: true)
    let keys = probe.smcKeys
    print("== Hardware capabilities (read-only probe)")
    print("SMC available:        \(probe.smcAvailable)")
    print("Intel:                \(probe.isIntel)")
    print("native limit (MCL):   \(probe.nativeLimit)")
    print("SMC charge inhibit:   \(keys.inhibit?.rawValue ?? "none")")
    print("SMC adapter disable:  \(keys.adapter?.rawValue ?? "none")")
    print("SMC LED (ACLC):       \(keys.led)")
    print("Intel BCLM:           \(keys.bclm)")
    print("chosen backend:       \(plan.kind.rawValue)")
    let verified = plan.available.intersection(probe.nativeLimit ? [.targetLimit] : [])
    print("enforces with --enable-writes: \(verified.names)")
    print("enforces with --enable-writes --enable-smc-writes (experimental, spike E2/E3): \(plan.available.names)")
    print("limit values:         \(plan.limitCapabilityIsContinuous ? "continuous" : "native steps")")
    let backend = HardwareFactory.make(writesEnabled: false)
    print("built (writes disabled): \(backend.backendName), enforces \(backend.enforces.names)")
    print("hardware limit:       \(String(describing: await backend.hardwareLimit()))")
    for w in await backend.warnings() { print("warning: \(w)") }
}
