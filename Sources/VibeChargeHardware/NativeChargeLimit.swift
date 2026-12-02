import Foundation
import ObjectiveC

/// macOS's built-in charge limit ("MCL", macOS 26.4+ on Apple silicon), reached through the
/// private `PowerUISmartChargeClient` class in PowerUI.framework (spike S5).
///
/// Verified on macOS 27.0.1 / M4 (Phase 0): the getters work from an unprivileged, unsigned process,
/// and the supported limits are 80, 85, 90, 95 and 100.
/// `setLimit` verified in spike E1 (owner-approved) on macOS 27.0.1: works from an unprivileged, unsigned
/// process without any entitlement (85 → 90 → 85, read back each time; PowerUIAgent logged the change).
/// NOT verified: `temporarilyOverrideTarget`. Private API: may change with any macOS update, so every call
/// is guarded by `responds(to:)`.
public final class NativeChargeLimit: @unchecked Sendable { // wraps an ObjC client that is safe to call from any thread
    private let client: NSObject

    public enum Failure: Error, CustomStringConvertible {
        case unsupportedSelector(String)
        case powerUI(domain: String, code: Int, message: String)
        case rejected
        public var description: String {
            switch self {
            case .unsupportedSelector(let s): "PowerUI does not implement \(s) on this macOS"
            case .powerUI(let d, let c, let m): "PowerUI error \(d)#\(c): \(m)"
            case .rejected: "PowerUI rejected the request"
            }
        }
    }

    private typealias BoolNoArg = @convention(c) (AnyObject, Selector) -> Bool
    private typealias U64Err = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> UInt64
    private typealias U8Err = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> UInt8
    private typealias ObjErr = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> AnyObject?
    private typealias BoolErr = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>) -> Bool
    private typealias SetU8Err = @convention(c) (AnyObject, Selector, UInt8, UnsafeMutablePointer<NSError?>) -> Bool

    /// Returns nil when PowerUI or the client class is not available (Intel, older macOS).
    public init?(clientName: String = "VibeCharge") {
        guard dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI", RTLD_LAZY) != nil,
              let cls = NSClassFromString("PowerUISmartChargeClient") as? NSObject.Type else { return nil }
        let initSel = NSSelectorFromString("initWithClientName:")
        guard cls.instancesRespond(to: initSel),
              let raw = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject,
              let obj = raw.perform(initSel, with: clientName)?.takeUnretainedValue() as? NSObject
        else { return nil }
        client = obj
    }

    private func fn<T>(_ name: String, _ type: T.Type) throws -> (Selector, T) {
        let sel = NSSelectorFromString(name)
        guard client.responds(to: sel) else { throw Failure.unsupportedSelector(name) }
        return (sel, unsafeBitCast(client.method(for: sel), to: type))
    }

    private func check(_ error: NSError?) throws {
        if let e = error { throw Failure.powerUI(domain: e.domain, code: e.code, message: e.localizedDescription) }
    }

    // MARK: Getters (verified read-only, unprivileged)

    public var isSupported: Bool {
        guard let (s, f) = try? fn("isMCLSupported", BoolNoArg.self) else { return false }
        return f(client, s)
    }

    public func isEnabled() throws -> Bool {
        var e: NSError?; let (s, f) = try fn("isMCLCurrentlyEnabled:", U64Err.self)
        let v = f(client, s, &e); try check(e); return v != 0
    }

    public func currentLimit() throws -> Int {
        var e: NSError?; let (s, f) = try fn("getMCLLimitWithError:", U8Err.self)
        let v = f(client, s, &e); try check(e); return Int(v)
    }

    public func availableLimits() throws -> [Int] {
        var e: NSError?; let (s, f) = try fn("availableChargeLimitsWithError:", ObjErr.self)
        let v = f(client, s, &e); try check(e)
        return ((v as? [NSNumber]) ?? []).map(\.intValue)
    }

    /// Optimized Battery Charging (PowerUI calls it "smart charging").
    public func isOptimizedChargingEnabled() throws -> Bool {
        var e: NSError?; let (s, f) = try fn("isSmartChargingCurrentlyEnabled:", U64Err.self)
        let v = f(client, s, &e); try check(e); return v != 0
    }

    // MARK: Setters (require explicit opt-in in the daemon; setLimit verified in spike E1, the override is not)

    public func setLimit(_ percent: Int) throws {
        var e: NSError?; let (s, f) = try fn("setMCLLimit:error:", SetU8Err.self)
        let ok = f(client, s, UInt8(clamping: percent), &e); try check(e)
        if !ok { throw Failure.rejected }
    }

    /// Temporary override of the target (candidate mechanism for Top Up, F05).
    public func temporarilyOverrideTarget(_ percent: Int) throws {
        var e: NSError?; let (s, f) = try fn("temporarilyOverrideMCLTargetSoC:error:", SetU8Err.self)
        let ok = f(client, s, UInt8(clamping: percent), &e); try check(e)
        if !ok { throw Failure.rejected }
    }
}
