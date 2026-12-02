import Foundation
import IOKit.pwr_mgt
import VibeChargeCore

/// The IOKit calls used for power assertions, injectable so idempotency can be tested without IOKit.
public struct PowerAssertionAPI: Sendable {
    /// Creates an assertion of `type` named `name`; returns its id, or nil on failure.
    public var create: @Sendable (_ type: String, _ name: String) -> IOPMAssertionID?
    public var release: @Sendable (IOPMAssertionID) -> Void

    public init(create: @escaping @Sendable (String, String) -> IOPMAssertionID?, release: @escaping @Sendable (IOPMAssertionID) -> Void) {
        self.create = create; self.release = release
    }

    public static let live = PowerAssertionAPI(
        create: { type, name in
            var id = IOPMAssertionID(0)
            let r = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id)
            return r == kIOReturnSuccess ? id : nil
        },
        release: { _ = IOPMAssertionRelease($0) })
}

/// Sleep prevention (F11, F14, discharge/calibration keep-awake) through IOPM assertions.
///
/// - system: `PreventSystemSleep`. Whether it also keeps a lid-closed Mac awake while the adapter is disabled
///   (PID F02 clamshell discharge) is NOT verified: with the adapter off the Mac may count as on battery.
/// - display: `PreventUserIdleDisplaySleep`.
///
/// Both setters are idempotent: turning on an assertion that is held keeps the existing one (the reason is
/// updated only by releasing first). Assertions are released on deinit and die with the process anyway.
public actor IOKitSleepAssertions: SleepAssertionControlling {
    public static let systemType = "PreventSystemSleep"        // kIOPMAssertionTypePreventSystemSleep
    public static let displayType = "PreventUserIdleDisplaySleep" // kIOPMAssertionTypePreventUserIdleDisplaySleep
    public static let namePrefix = "VibeCharge"

    private let api: PowerAssertionAPI
    private var systemID: IOPMAssertionID?
    private var displayID: IOPMAssertionID?

    public init(api: PowerAssertionAPI = .live) { self.api = api }

    deinit {
        if let systemID { api.release(systemID) }
        if let displayID { api.release(displayID) }
    }

    public var isPreventingSystemSleep: Bool { systemID != nil }
    public var isPreventingDisplaySleep: Bool { displayID != nil }

    public func setPreventSystemSleep(_ on: Bool, reason: String) async {
        systemID = toggle(systemID, on: on, type: Self.systemType, reason: reason)
    }

    public func setPreventDisplaySleep(_ on: Bool, reason: String) async {
        displayID = toggle(displayID, on: on, type: Self.displayType, reason: reason)
    }

    public static func assertionName(_ reason: String) -> String { "\(namePrefix): \(reason)" }

    private func toggle(_ current: IOPMAssertionID?, on: Bool, type: String, reason: String) -> IOPMAssertionID? {
        switch (on, current) {
        case (true, .some): return current
        case (true, .none): return api.create(type, Self.assertionName(reason))
        case (false, .some(let id)): api.release(id); return nil
        case (false, .none): return nil
        }
    }
}
