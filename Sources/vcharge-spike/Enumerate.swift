import Foundation
import VibeChargeHardware

/// Lists SMC keys whose names start with one of the prefixes (read-only).
func enumerateKeys(prefixes: [String]) {
    guard let smc = try? SMC(), let n = try? smc.keyCount() else { print("enumeration unavailable"); return }
    print("SMC key count: \(n)")
    for i in 0..<n {
        guard let key = try? smc.key(at: i), prefixes.contains(where: { key.name.hasPrefix($0) }) else { continue }
        if let v = try? smc.read(key) {
            print("\(key.name)  type=\(v.type) size=\(v.bytes.count) value=[\(v.bytes.map { String(format: "%02x", $0) }.joined(separator: " "))]")
        } else {
            print("\(key.name)  (not readable unprivileged)")
        }
    }
}
