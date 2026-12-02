import Foundation
import Testing
@testable import VibeChargeCore

@Suite("Feature models")
struct FeatureModelTests {
    @Test("ScheduleAction JSON is {type, value}", arguments: [
        (ScheduleAction.setLimit(80), #"{"type":"set-limit","value":80}"#),
        (.dischargeTo(50), #"{"type":"discharge","value":50}"#),
        (.calibrate, #"{"type":"calibrate"}"#),
        (.lowPowerOn, #"{"type":"lpm-on"}"#),
    ])
    func actionJSON(action: ScheduleAction, json: String) throws {
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        #expect(String(decoding: try enc.encode(action), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(ScheduleAction.self, from: Data(json.utf8)) == action)
    }

    @Test func actionNeedsValue() {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ScheduleAction.self, from: Data(#"{"type":"set-limit"}"#.utf8)) }
        #expect(ScheduleAction(cliName: "warp", value: nil) == nil)
    }

    @Test("Low Power Mode policy wins over the energy mode", arguments: [
        (LowPowerModePolicy.alwaysOff, EnergyMode.high, EnergyMode.high),
        (.alwaysOn, .low, .low),
        (.batteryOnly, .low, .high),
        (.adapterOnly, .high, .low),
    ])
    func effectiveModes(lpm: LowPowerModePolicy, battery: EnergyMode, adapter: EnergyMode) {
        var s = Settings()
        s.powerModeLPM = lpm; s.powerModeBattery = .high; s.powerModeAdapter = .high
        #expect(s.effectiveEnergyModes.battery == battery && s.effectiveEnergyModes.adapter == adapter)
    }

    @Test func ledOverrideAndAlwaysOff() {
        var e = PolicyEngine()
        var s = Settings()
        let b = BatteryTelemetry(percent: 70, isCharging: true, externalConnected: true)
        e.setLEDOverride(.green)
        #expect(e.evaluate(PolicyInput(settings: s, battery: b, now: Date(), macOSCalibrationActive: false)).led == .green)
        s.ledMode = .alwaysOff
        #expect(e.evaluate(PolicyInput(settings: s, battery: b, now: Date(), macOSCalibrationActive: false)).led == .off)
        e.setLEDOverride(nil)
        #expect(e.runtime.ledOverride == nil)
    }
}

@Suite("Mach service name resolution")
struct ServiceNameTests {
    @Test func readsEnclosingAppInfoPlist() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vc-sn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Test.app/Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["VCMachServiceName": "org.example.test.vibecharge.daemon"],
                                                       format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        #expect(BuildIdentity.appServiceName(executable: contents.appendingPathComponent("MacOS/vcharge")) == "org.example.test.vibecharge.daemon")
        #expect(BuildIdentity.appServiceName(executable: root.appendingPathComponent("bin/vcharge")) == nil)
    }
}
