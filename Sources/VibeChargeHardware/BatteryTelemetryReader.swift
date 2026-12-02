import Foundation
import IOKit
import VibeChargeCore

/// Reads the AppleSmartBattery IORegistry entry and converts it to `BatteryTelemetry`.
/// Parsing is a pure function over the property dictionary so it can be tested with fixtures.
public struct BatteryTelemetryReader: Sendable {
    public init() {}

    public enum ReadError: Error { case noBattery, noProperties }

    public func read() throws -> BatteryTelemetry {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { throw ReadError.noBattery }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else { throw ReadError.noProperties }
        return Self.parse(dict)
    }

    // MARK: - Pure parsing

    /// IOKit reports some signed quantities (Amperage, BatteryPower) through unsigned 64-bit numbers,
    /// e.g. -434 shows up as 18446744073709551182. Reinterpret the bit pattern as signed.
    static func signed(_ any: Any?) -> Int? {
        guard let n = any as? NSNumber else { return nil }
        let objCType = String(cString: n.objCType)
        if objCType == "Q" || objCType == "L" || objCType == "I" {
            return Int(Int64(bitPattern: n.uint64Value))
        }
        return n.intValue
    }

    static func int(_ any: Any?) -> Int? { (any as? NSNumber)?.intValue }
    static func bool(_ any: Any?) -> Bool? { (any as? NSNumber)?.boolValue }

    /// 65535 means "unknown/not applicable" for time estimates.
    static func minutes(_ any: Any?) -> Int? {
        guard let v = int(any), v != 65535, v >= 0 else { return nil }
        return v
    }

    public static func parse(_ d: [String: Any]) -> BatteryTelemetry {
        let batteryData = d["BatteryData"] as? [String: Any] ?? [:]
        let telemetry = d["PowerTelemetryData"] as? [String: Any] ?? [:]
        let adapterDict = d["AdapterDetails"] as? [String: Any]

        let percent = int(d["CurrentCapacity"]) ?? 0
        let remaining = int(batteryData["RemainingCapacity"]) ?? int(d["AppleRawCurrentCapacity"])
        let fullCharge = int(batteryData["FullChargeCapacity"]) ?? int(d["AppleRawMaxCapacity"])
        let nominal = int(batteryData["NominalChargeCapacity"]) ?? int(d["NominalChargeCapacity"])
        let design = int(batteryData["DesignCapacity"]) ?? int(d["DesignCapacity"])

        var hardwarePercent: Int?
        if let r = remaining, let f = fullCharge, f > 0 {
            hardwarePercent = min(100, Int((Double(r) / Double(f) * 100).rounded()))
        }
        var maxCapacity: Int?
        if let n = nominal ?? fullCharge, let des = design, des > 0 {
            maxCapacity = Int((Double(n) / Double(des) * 100).rounded(.down))
        }

        // Temperature in IOKit is centi-°C on older systems; absent on recent macOS (then read from SMC).
        var temperature: Double?
        if let t = int(d["Temperature"]), t > 0 { temperature = Double(t) / 100 }
        else if let t = int(batteryData["Temperature"]), t > 0 { temperature = Double(t) / 100 }

        let amperageMA = signed(d["InstantAmperage"]) ?? signed(d["Amperage"])
        let batteryPowerMW = signed(batteryData["BatteryPower"]) ?? signed(telemetry["BatteryPower"])

        var adapter: AdapterTelemetry?
        if let a = adapterDict, !a.isEmpty, bool(d["ExternalConnected"]) == true {
            adapter = AdapterTelemetry(
                name: (a["Name"] as? String)?.trimmingCharacters(in: .whitespaces),
                watts: int(a["Watts"]),
                voltageV: int(a["AdapterVoltage"]).map { Double($0) / 1000 },
                currentA: int(a["Current"]).map { Double($0) / 1000 },
                isWireless: bool(a["IsWireless"]))
        }

        var power: PowerFlow?
        if let inMW = int(telemetry["SystemPowerIn"]), let loadMW = int(telemetry["SystemLoad"]) {
            // Sign convention: BatteryPower < 0 → battery supplies the system.
            power = PowerFlow(adapterInW: Double(inMW) / 1000,
                              batteryW: Double(batteryPowerMW ?? (inMW - loadMW)) / 1000,
                              systemLoadW: Double(loadMW) / 1000)
        }

        return BatteryTelemetry(
            percent: percent,
            hardwarePercent: hardwarePercent,
            isCharging: bool(d["IsCharging"]) ?? false,
            externalConnected: bool(d["ExternalConnected"]) ?? false,
            fullyCharged: bool(d["FullyCharged"]) ?? false,
            temperatureC: temperature,
            voltageV: int(d["Voltage"]).map { Double($0) / 1000 },
            currentA: amperageMA.map { Double($0) / 1000 },
            batteryPowerW: batteryPowerMW.map { Double($0) / 1000 },
            cycleCount: int(d["CycleCount"]),
            maxCapacityPercent: maxCapacity,
            designCapacitymAh: design,
            fullChargeCapacitymAh: fullCharge,
            timeToEmptyMin: minutes(d["AvgTimeToEmpty"]) ?? minutes(d["TimeRemaining"]),
            timeToFullMin: minutes(d["AvgTimeToFull"]),
            adapter: adapter,
            power: power)
    }
}
