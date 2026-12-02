import Foundation
import VibeChargeCore

/// Apple silicon backend for macOS 26.4+: enforces the policy through macOS's own charge limit (MCL).
///
/// Mapping (spike report, decisions 1–3):
/// - charge limit / pause / top up / calibration charge phases → MCL target, quantised to the supported steps
/// - discharge → MCL below the current level (PowerUI drains to the MCL by itself: "DischargingToMCL")
/// - temperature → SMC `TB0T`
///
/// Writes happen only when `writesEnabled` is true (daemon flag `--enable-writes`); otherwise the backend is
/// read-only (PID §8.5). The setter (`setMCLLimit:error:`) was verified in spike E1 on macOS 27.0.1 (M4):
/// it works from an unprivileged, unsigned process and the new limit reads back.
public final class NativeLimitBackend: ChargeHardware, @unchecked Sendable { // mutable state guarded by lock
    public let backendName = "native-mcl"
    /// The native limit can only enforce a target level. It cannot stop charging independently of the target,
    /// disconnect the adapter, keep the Mac awake or drive the LED, so features that need those are rejected.
    public let enforces: ControlCapability
    public let limitCapability: Settings.LimitCapability

    private let mcl: NativeChargeLimit
    private let smc: (any SMCAccess)?
    private let reader = BatteryTelemetryReader()
    private let calibrationDetector = MacOSCalibrationDetector()
    private let lock = NSLock()
    private var lastWrittenTarget: Int?

    public convenience init?(writesEnabled: Bool) {
        self.init(writesEnabled: writesEnabled, smc: try? SMC())
    }

    /// - Parameter smc: used only to read the battery temperature (`TB0T`); never written by this backend.
    public init?(writesEnabled: Bool, smc: (any SMCAccess)?) {
        guard let mcl = NativeChargeLimit(), mcl.isSupported else { return nil }
        self.mcl = mcl
        self.smc = smc
        self.enforces = writesEnabled ? [.targetLimit] : []
        let steps = (try? mcl.availableLimits()) ?? [80, 85, 90, 95, 100]
        self.limitCapability = .nativeSteps(steps.sorted())
    }

    public func readTelemetry() async throws -> BatteryTelemetry {
        var t = try reader.read()
        if t.temperatureC == nil, let smc { t.temperatureC = SMCTemperature.batteryCelsius(smc) }
        return t
    }

    public func isMacOSCalibrationActive() async -> Bool { await calibrationDetector.isActive() }

    public func hardwareLimit() async -> Int? {
        guard (try? mcl.isEnabled()) == true else { return 100 }
        return try? mcl.currentLimit()
    }

    public func apply(_ decision: PolicyDecision) async throws {
        guard canControl else { return }
        guard case .nativeSteps(let steps) = limitCapability else { return }
        // macOS calibration: hands off entirely.
        if decision.state == .macosCalibration { return }
        let target = Self.quantise(decision.targetLimit, steps: steps)
        let current = try? mcl.currentLimit()
        let alreadyWritten = lock.withLock { lastWrittenTarget == target }
        if current == target && alreadyWritten { return }
        try mcl.setLimit(target)
        lock.withLock { lastWrittenTarget = target }
    }

    /// Native MCL never strands the battery (macOS manages it), so there is nothing to undo here.
    /// SMC outputs (adapter-disable, LED) are restored by `SMCChargeBackend` inside `CompositeBackend`.
    public func restoreDefaults() async throws {}

    public func warnings() async -> [String] {
        var w: [String] = []
        if (try? mcl.isOptimizedChargingEnabled()) == true {
            w.append("Optimized Battery Charging is on; turn it off in System Settings → Battery so it doesn't override the limit")
        }
        if (try? mcl.isEnabled()) == false {
            w.append("the macOS charge limit is currently disabled")
        }
        if canControl {
            w.append("with the native macOS limit, a Mac above the limit drains to it (it does not hold at the current level)")
        }
        return w
    }

    /// Smallest supported step at or above `value` (the largest step when none is). Used when an SMC inhibit
    /// holds the exact limit, so the native limit must never stop charging below it.
    public static func quantiseUp(_ value: Int, steps: [Int]) -> Int {
        steps.filter { $0 >= value }.min() ?? steps.max() ?? value
    }

    /// Rounds to the nearest supported step, preferring the lower step on ties (safer for battery health).
    public static func quantise(_ value: Int, steps: [Int]) -> Int {
        steps.min { a, b in
            let da = abs(a - value), db = abs(b - value)
            return da == db ? a < b : da < db
        } ?? value
    }
}

/// Heuristic detection of macOS-forced calibration (spike S6): looks for PowerUIAgent's
/// "ChargingUpForGauging" / "mitigations are in place" log lines. Cached because `log show` is expensive.
public actor MacOSCalibrationDetector {
    private var cached: (date: Date, active: Bool)?
    private let ttl: TimeInterval = 120

    public init() {}

    public func isActive() async -> Bool {
        if let c = cached, Date().timeIntervalSince(c.date) < ttl { return c.active }
        let active = Self.query()
        cached = (Date(), active)
        return active
    }

    static func query() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["show", "--last", "15m", "--style", "compact",
                       "--predicate", #"process == "PowerUIAgent" AND (eventMessage CONTAINS "ChargingUpForGauging" OR eventMessage CONTAINS "mitigations are in place")"#]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return text.contains("ChargingUpForGauging") || text.contains("mitigations are in place")
    }
}

/// Wraps another backend and never writes (used when no controllable backend exists). PID §8.5.
public struct ReadOnlyBackend: ChargeHardware {
    public let backendName = "read-only"
    public let enforces: ControlCapability = []
    public let limitCapability: Settings.LimitCapability = .continuous
    private let reader = BatteryTelemetryReader()

    public init() {}
    public func readTelemetry() async throws -> BatteryTelemetry { try reader.read() }
    public func isMacOSCalibrationActive() async -> Bool { false }
    public func hardwareLimit() async -> Int? { nil }
    public func apply(_ decision: PolicyDecision) async throws {}
    public func restoreDefaults() async throws {}
    public func warnings() async -> [String] { ["no supported charge-control mechanism detected on this Mac"] }
}
