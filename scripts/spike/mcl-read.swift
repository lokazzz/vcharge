// Spike S5 (read-only): queries macOS's native charge limit (MCL) via the private PowerUI client.
// Calls ONLY getter methods. Never calls set*/enable*/disable*/temporarily*.
import Foundation
import ObjectiveC

guard dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI", RTLD_LAZY) != nil,
      let cls = NSClassFromString("PowerUISmartChargeClient") as? NSObject.Type else { print("PowerUI unavailable"); exit(1) }

let alloc = cls.perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
let client = alloc.perform(NSSelectorFromString("initWithClientName:"), with: "vibecharge-spike")!.takeUnretainedValue() as! NSObject

typealias BoolNoArg = @convention(c) (AnyObject, Selector) -> Bool
typealias U64Err = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> UInt64
typealias U8Err = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> UInt8
typealias ObjErr = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> AnyObject?

func imp<T>(_ sel: String, _ t: T.Type) -> (Selector, T) {
    let s = NSSelectorFromString(sel)
    return (s, unsafeBitCast(client.method(for: s), to: t))
}
func report(_ label: String, _ value: Any?, _ err: NSError?) {
    print("\(label): \(value.map { "\($0)" } ?? "nil")\(err.map { "  error=\($0.domain)#\($0.code) \($0.localizedDescription)" } ?? "")")
}

do { let (s, f) = imp("isMCLSupported", BoolNoArg.self); print("isMCLSupported: \(f(client, s))") }
do { var e: NSError?; let (s, f) = imp("isMCLCurrentlyEnabled:", U64Err.self); let v = f(client, s, &e); report("isMCLCurrentlyEnabled", v, e) }
do { var e: NSError?; let (s, f) = imp("getMCLLimitWithError:", U8Err.self); let v = f(client, s, &e); report("getMCLLimit", v, e) }
do { var e: NSError?; let (s, f) = imp("availableChargeLimitsWithError:", ObjErr.self); let v = f(client, s, &e); report("availableChargeLimits", v, e) }
do { var e: NSError?; let (s, f) = imp("currentChargeLimit:", U64Err.self); let v = f(client, s, &e); report("currentChargeLimit", v, e) }
do { var e: NSError?; let (s, f) = imp("isSmartChargingCurrentlyEnabled:", U64Err.self); let v = f(client, s, &e); report("isSmartChargingCurrentlyEnabled (OBC)", v, e) }
