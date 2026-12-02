// vcharge-spike: READ-ONLY hardware probe for Phase 0 (PID §7.2).
// Never writes: SMCWriteGate is never enabled here and only getters are called.
// Output contains no serial numbers or identifiers, so it is safe to paste into docs/spike.
import Foundation
import VibeChargeHardware

let candidateKeys: [(String, String)] = [
    ("CH0B", "S1 charge inhibit (older Apple silicon firmware)"),
    ("CH0C", "S1 charge inhibit (older Apple silicon firmware)"),
    ("CHTE", "S1 charge inhibit (newer Apple silicon firmware)"),
    ("CH0I", "S2 adapter disable / force discharge (older)"),
    ("CHIE", "S2 adapter disable / force discharge (newer)"),
    ("CH0J", "S2 adapter-related (unknown)"),
    ("ACLC", "S3 MagSafe LED control (Apple silicon)"),
    ("BCLM", "S4 Intel persistent charge limit"),
    ("BFCL", "S4 Intel final charge level / LED threshold"),
    ("CHWA", "Apple silicon 80% optimized-charge flag (reported)"),
    ("CHBI", "charger current (reported)"),
    ("B0TE", "battery temperature (reported)"),
    ("TB0T", "battery temperature sensor 0 (reported)"),
    ("B0RM", "battery remaining capacity (reported)"),
    ("B0FC", "battery full charge capacity (reported)"),
]

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }

if CommandLine.arguments.contains("--capabilities") {
    await printCapabilities()
    exit(0)
}
if CommandLine.arguments.contains("--enumerate") {
    enumerateKeys(prefixes: Array(CommandLine.arguments.drop { $0 != "--enumerate" }.dropFirst()))
    exit(0)
}
print("== SMC key probe (read-only)")
do {
    let smc = try SMC()
    for (k, why) in candidateKeys {
        let key = SMCKey(k)
        do {
            let v = try smc.read(key)
            print("\(k)  present  type=\(v.type) size=\(v.bytes.count) value=[\(hex(v.bytes))]  — \(why)")
        } catch SMCError.keyNotFound {
            print("\(k)  absent   — \(why)")
        } catch {
            print("\(k)  error    \(error) — \(why)")
        }
    }
} catch {
    print("SMC unavailable: \(error)")
}

print("\n== Native charge limit (MCL) via PowerUI (getters only)")
if let mcl = NativeChargeLimit() {
    print("supported: \(mcl.isSupported)")
    print("enabled:   \(String(describing: try? mcl.isEnabled()))")
    print("limit:     \(String(describing: try? mcl.currentLimit()))")
    print("available: \(String(describing: try? mcl.availableLimits()))")
    print("optimizedBatteryCharging: \(String(describing: try? mcl.isOptimizedChargingEnabled()))")
} else {
    print("PowerUI client unavailable on this OS")
}

print("\n== Battery telemetry (IOKit AppleSmartBattery)")
if let t = try? BatteryTelemetryReader().read() {
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try enc.encode(t), as: UTF8.self))
} else {
    print("AppleSmartBattery not found (desktop Mac?)")
}
