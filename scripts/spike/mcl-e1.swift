// Spike experiment E1 (owner-approved): can a third-party process change macOS's native charge limit?
// Sets the MCL to a test value, reads it back, then restores the ORIGINAL value and reads back again.
// Usage: swift scripts/spike/mcl-e1.swift [testValue]   (default 90; run once unprivileged, once with sudo)
// Only touches setMCLLimit:error:. Never enables/disables MCL or calls temporarily* methods.
import Foundation
import ObjectiveC

guard dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI", RTLD_LAZY) != nil,
      let cls = NSClassFromString("PowerUISmartChargeClient") as? NSObject.Type else { print("PowerUI unavailable"); exit(1) }
let client = cls.perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
    .perform(NSSelectorFromString("initWithClientName:"), with: "vibecharge-spike")!.takeUnretainedValue() as! NSObject

typealias U8Err = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> UInt8
typealias SetU8Err = @convention(c) (AnyObject, Selector, UInt8, UnsafeMutablePointer<NSError?>) -> Bool
func imp<T>(_ sel: String, _ t: T.Type) -> (Selector, T) {
    let s = NSSelectorFromString(sel)
    guard client.responds(to: s) else { print("missing selector \(sel)"); exit(1) }
    return (s, unsafeBitCast(client.method(for: s), to: t))
}
func errText(_ e: NSError?) -> String { e.map { "  error=\($0.domain)#\($0.code) \($0.localizedDescription)" } ?? "" }

func read() -> Int {
    var e: NSError?; let (s, f) = imp("getMCLLimitWithError:", U8Err.self)
    let v = Int(f(client, s, &e)); print("  read-back: \(v)\(errText(e))"); return v
}
func set(_ v: Int) -> Bool {
    var e: NSError?; let (s, f) = imp("setMCLLimit:error:", SetU8Err.self)
    let ok = f(client, s, UInt8(v), &e); print("  setMCLLimit(\(v)) -> \(ok)\(errText(e))"); return ok
}

let test = CommandLine.arguments.count > 1 ? Int(CommandLine.arguments[1]) ?? 90 : 90
guard [80, 85, 90, 95, 100].contains(test) else { print("test value must be 80/85/90/95/100"); exit(2) }
print("uid=\(getuid()) euid=\(geteuid())")
print("before:"); let original = read()
print("set test value:"); _ = set(test); Thread.sleep(forTimeInterval: 1); let after = read()
print("restore original:"); _ = set(original); Thread.sleep(forTimeInterval: 1); let restored = read()
print("RESULT: changed=\(after == test && after != original) restored=\(restored == original)")
exit(restored == original ? 0 : 3)
