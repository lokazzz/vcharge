import Foundation

/// Which parts of a `PolicyDecision` a backend can actually enforce. Commands and settings that need
/// an output the active backend cannot enforce are rejected with exit 5 instead of silently doing nothing.
public struct ControlCapability: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Enforce a target state of charge (e.g. the macOS native charge limit).
    public static let targetLimit = ControlCapability(rawValue: 1 << 0)
    /// Stop charging at any level, independent of a target (SMC charge inhibit). Needed by Sailing, Heat, sleep rules.
    public static let chargeInhibit = ControlCapability(rawValue: 1 << 1)
    /// Run from the battery while plugged in (SMC adapter disable). Needed by Calibration's discharge to 10%.
    public static let adapterDisable = ControlCapability(rawValue: 1 << 2)
    /// Hold power assertions to keep the Mac awake.
    public static let sleepPrevention = ControlCapability(rawValue: 1 << 3)
    /// Drive the MagSafe LED.
    public static let led = ControlCapability(rawValue: 1 << 4)

    public static let all: ControlCapability = [.targetLimit, .chargeInhibit, .adapterDisable, .sleepPrevention, .led]

    public var names: [String] {
        [(ControlCapability.targetLimit, "target-limit"), (.chargeInhibit, "charge-inhibit"), (.adapterDisable, "adapter-disable"),
         (.sleepPrevention, "sleep-prevention"), (.led, "led")].filter { contains($0.0) }.map(\.1)
    }
}

/// Hardware abstraction (PID §7.2). Implementations: native macOS limit, SMC (Apple silicon/Intel),
/// read-only, and `SimulatedHardware` for tests and demos.
public protocol ChargeHardware: Sendable {
    /// Short identifier shown in `vcharge status` (e.g. "native-mcl", "simulated", "read-only").
    var backendName: String { get }
    var limitCapability: Settings.LimitCapability { get }
    /// Outputs this backend really enforces. Empty = read-only (PID §8.5).
    var enforces: ControlCapability { get }

    func readTelemetry() async throws -> BatteryTelemetry
    func isMacOSCalibrationActive() async -> Bool
    /// The limit currently in force on the Mac (e.g. the macOS native limit), if the backend can read it.
    func hardwareLimit() async -> Int?
    /// Enforces a policy decision. Must be idempotent.
    func apply(_ decision: PolicyDecision) async throws
    /// Fail-safe: re-enable charging and the adapter, hand the LED back to the system (PID §8.1).
    func restoreDefaults() async throws
    func warnings() async -> [String]
    /// Uninstall (PID §8.4): restore defaults AND undo persistent state, e.g. Intel BCLM back to 100.
    /// Defaults to `restoreDefaults()`.
    func factoryReset() async throws
}

public extension ChargeHardware {
    var canControl: Bool { !enforces.isEmpty }
    func factoryReset() async throws { try await restoreDefaults() }
}

/// Deterministic in-memory battery used by tests and `VCHARGE_SIMULATED=1`. Never touches real hardware.
public actor SimulatedHardware: ChargeHardware {
    public nonisolated let backendName = "simulated"
    public nonisolated let limitCapability: Settings.LimitCapability
    public nonisolated let enforces: ControlCapability

    public private(set) var battery: BatteryTelemetry
    public private(set) var applied: [PolicyDecision] = []
    public private(set) var macOSCalibration = false
    public private(set) var restoreCount = 0
    public private(set) var failReads = false
    public private(set) var reportedHardwareLimit: Int?

    public init(battery: BatteryTelemetry = BatteryTelemetry(
                    percent: 72, hardwarePercent: 70, isCharging: true, externalConnected: true,
                    temperatureC: 31.5, voltageV: 12.6, currentA: 1.8, batteryPowerW: 22.7, cycleCount: 130,
                    maxCapacityPercent: 88, adapter: AdapterTelemetry(name: "USB-C Power Adapter", watts: 70, voltageV: 20, currentA: 3.5),
                    power: PowerFlow(adapterInW: 35, batteryW: 22.7, systemLoadW: 12.3)),
                limitCapability: Settings.LimitCapability = .continuous,
                enforces: ControlCapability = .all) {
        self.battery = battery
        self.limitCapability = limitCapability
        self.enforces = enforces
    }

    struct ReadFailure: Error {}

    public func readTelemetry() async throws -> BatteryTelemetry {
        if failReads { throw ReadFailure() }
        return battery
    }
    public func isMacOSCalibrationActive() async -> Bool { macOSCalibration }
    public func hardwareLimit() async -> Int? { reportedHardwareLimit }

    public func apply(_ decision: PolicyDecision) async throws {
        if applied.last != decision { applied.append(decision) }
        battery.isCharging = battery.externalConnected && !decision.chargingInhibited && !decision.adapterDisabled && battery.percent < 100
        battery.currentA = decision.adapterDisabled ? -1.2 : (battery.isCharging ? 1.8 : 0)
    }

    public func restoreDefaults() async throws { restoreCount += 1 }
    public func warnings() async -> [String] { [] }

    // Test controls
    public func set(percent: Int) { battery.percent = percent }
    public func set(plugged: Bool) { battery.externalConnected = plugged }
    public func set(temperature: Double?) { battery.temperatureC = temperature }
    public func set(macOSCalibration active: Bool) { macOSCalibration = active }
    public func set(failReads: Bool) { self.failReads = failReads }
    public func set(hardwareLimit: Int?) { reportedHardwareLimit = hardwareLimit }
}
