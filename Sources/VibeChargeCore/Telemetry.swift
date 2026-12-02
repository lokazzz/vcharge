import Foundation

/// Snapshot of battery and adapter readings. All values are already normalised to SI-ish units.
public struct BatteryTelemetry: Codable, Sendable, Equatable {
    /// Battery percentage as macOS shows it. All policy logic uses this value (PID F16).
    public var percent: Int
    /// State of charge from the battery management system (RemainingCapacity / FullChargeCapacity). Display only.
    public var hardwarePercent: Int?
    public var isCharging: Bool
    public var externalConnected: Bool
    public var fullyCharged: Bool
    public var temperatureC: Double?
    public var voltageV: Double?
    /// Signed: negative while discharging.
    public var currentA: Double?
    /// Signed battery power in watts: negative = battery is supplying power.
    public var batteryPowerW: Double?
    public var cycleCount: Int?
    /// Health as macOS shows it ("Maximum Capacity"): NominalChargeCapacity / DesignCapacity, floored.
    public var maxCapacityPercent: Int?
    public var designCapacitymAh: Int?
    public var fullChargeCapacitymAh: Int?
    public var timeToEmptyMin: Int?
    public var timeToFullMin: Int?
    public var adapter: AdapterTelemetry?
    public var power: PowerFlow?

    public init(percent: Int, hardwarePercent: Int? = nil, isCharging: Bool, externalConnected: Bool,
                fullyCharged: Bool = false, temperatureC: Double? = nil, voltageV: Double? = nil,
                currentA: Double? = nil, batteryPowerW: Double? = nil, cycleCount: Int? = nil,
                maxCapacityPercent: Int? = nil, designCapacitymAh: Int? = nil, fullChargeCapacitymAh: Int? = nil,
                timeToEmptyMin: Int? = nil, timeToFullMin: Int? = nil,
                adapter: AdapterTelemetry? = nil, power: PowerFlow? = nil) {
        self.percent = percent; self.hardwarePercent = hardwarePercent; self.isCharging = isCharging
        self.externalConnected = externalConnected; self.fullyCharged = fullyCharged
        self.temperatureC = temperatureC; self.voltageV = voltageV; self.currentA = currentA
        self.batteryPowerW = batteryPowerW; self.cycleCount = cycleCount
        self.maxCapacityPercent = maxCapacityPercent; self.designCapacitymAh = designCapacitymAh
        self.fullChargeCapacitymAh = fullChargeCapacitymAh
        self.timeToEmptyMin = timeToEmptyMin; self.timeToFullMin = timeToFullMin
        self.adapter = adapter; self.power = power
    }

    /// True while the battery is taking in meaningful charge current (used by Calibration's
    /// "100% and no longer drawing charge power" exit condition, PID F06).
    public var isDrawingChargeCurrent: Bool {
        if let a = currentA { return a > 0.05 }
        return isCharging
    }
}

public struct AdapterTelemetry: Codable, Sendable, Equatable {
    public var name: String?
    public var watts: Int?
    public var voltageV: Double?
    public var currentA: Double?
    public var isWireless: Bool?

    public init(name: String? = nil, watts: Int? = nil, voltageV: Double? = nil, currentA: Double? = nil, isWireless: Bool? = nil) {
        self.name = name; self.watts = watts; self.voltageV = voltageV; self.currentA = currentA; self.isWireless = isWireless
    }
}

/// Power flow (PID F21), in watts.
public struct PowerFlow: Codable, Sendable, Equatable {
    /// Power entering the system from the adapter.
    public var adapterInW: Double
    /// Signed: positive = battery charging, negative = battery supplying the system.
    public var batteryW: Double
    /// Power consumed by the Mac.
    public var systemLoadW: Double

    public init(adapterInW: Double, batteryW: Double, systemLoadW: Double) {
        self.adapterInW = adapterInW; self.batteryW = batteryW; self.systemLoadW = systemLoadW
    }
}
