import Foundation
import Testing
@testable import VibeChargeHardware
import VibeChargeCore

private func fixture(_ name: String) throws -> [String: Any] {
    let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "plist"))
    let data = try Data(contentsOf: url)
    return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
}

@Suite("BatteryTelemetryReader.parse")
struct BatteryTelemetryReaderTests {
    @Test("Apple silicon: percentages, hardware %, health, signed values, power flow")
    func appleSilicon() throws {
        let t = BatteryTelemetryReader.parse(try fixture("apple-silicon-plugged-at-limit"))
        #expect(t.percent == 100)
        #expect(t.hardwarePercent == 96)              // 5169 / 5383
        #expect(t.maxCapacityPercent == 88)           // 5535 / 6249 floored, matches system_profiler
        #expect(t.cycleCount == 130)
        #expect(t.externalConnected)
        #expect(!t.isCharging)
        #expect(t.currentA == -0.034)                 // unsigned bit pattern reinterpreted
        #expect(t.batteryPowerW == -0.434)
        #expect(t.voltageV == 12.783)
        #expect(t.timeToEmptyMin == 7754)
        #expect(t.timeToFullMin == nil)               // 65535 = unknown
        #expect(t.temperatureC == nil)                // absent on macOS 27 IOKit; comes from SMC
        #expect(t.adapter == AdapterTelemetry(name: "70W USB-C Power Adapter", watts: 68, voltageV: 20, currentA: 3.4, isWireless: false))
        #expect(t.power == PowerFlow(adapterInW: 0.232, batteryW: -0.434, systemLoadW: 0.666))
        #expect(!t.isDrawingChargeCurrent)
    }

    @Test("Legacy layout: raw capacities, top-level temperature, unplugged")
    func legacy() throws {
        let t = BatteryTelemetryReader.parse(try fixture("intel-on-battery-legacy"))
        #expect(t.percent == 62)
        #expect(t.hardwarePercent == 62)              // 3100 / 5000
        #expect(t.maxCapacityPercent == 83)           // 5000 / 6000 floored
        #expect(t.temperatureC == 30.5)
        #expect(t.currentA == -1.5)
        #expect(t.adapter == nil)
        #expect(t.power == nil)
        #expect(t.timeToEmptyMin == 180)
    }

    @Test("Empty dictionary does not crash")
    func empty() {
        let t = BatteryTelemetryReader.parse([:])
        #expect(t.percent == 0)
        #expect(t.hardwarePercent == nil)
    }
}

@Suite("NativeLimitBackend.quantise")
struct QuantiseTests {
    @Test("Nearest supported step, lower on ties", arguments: [(60, 80), (80, 80), (82, 80), (83, 85), (87, 85), (88, 90), (100, 100), (101, 100)])
    func quantise(value: Int, expected: Int) {
        #expect(NativeLimitBackend.quantise(value, steps: [80, 85, 90, 95, 100]) == expected)
    }
}
