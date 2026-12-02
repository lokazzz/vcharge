import Testing
@testable import VibeChargeCore

@Suite("Settings catalogue (PID §6.4)")
struct SettingsCatalogueTests {
    @Test("Defaults match the PID")
    func defaults() {
        let s = Settings()
        #expect(s.limit == 80)
        #expect(!s.limitAllowBelow80)
        #expect(!s.autoDischarge)
        #expect(!s.sailingEnabled && s.sailingInterval == 5)
        #expect(!s.heatEnabled && s.heatMaxTempC == 35)
        #expect(s.calibrationAfterMacOS == .dischargeToLimit)
        #expect(s.persistWhenClosed)
        #expect(s.sleepReenableAt == 20)
        #expect(s.safetyCriticalFloor == 5)
        #expect(s.scheduleWake)
    }

    @Test("Every key round-trips through set/get as text")
    func roundTrip() throws {
        var s = Settings()
        for d in SettingsCatalogue.all {
            let current = d.get(s)
            try SettingsCatalogue.set(d.key, to: current.text, in: &s)
            #expect(d.get(s) == current, "\(d.key)")
        }
    }

    @Test("Keys are unique, kebab-case and dot-namespaced")
    func keyStyle() {
        let keys = SettingsCatalogue.all.map(\.key)
        #expect(Set(keys).count == keys.count)
        for k in keys { #expect(k.range(of: #"^[a-z0-9]+([.-][a-z0-9]+)*$"#, options: .regularExpression) != nil, "\(k)") }
    }

    @Test("Range validation", arguments: [
        ("limit", "19"), ("limit", "101"), ("sailing.interval", "0"), ("sailing.interval", "21"),
        ("heat.max-temp", "24"), ("heat.max-temp", "51"), ("safety.critical-floor", "10"),
        ("sleep.reenable-at", "4"), ("auto-discharge", "maybe"), ("calibration.after-macos", "sometimes"),
        ("power-mode.lpm", "turbo"),
    ])
    func rejectsOutOfRange(key: String, value: String) {
        var s = Settings()
        #expect(throws: SettingsError.self) { try SettingsCatalogue.set(key, to: value, in: &s) }
    }

    @Test("Unknown key is rejected")
    func unknownKey() {
        var s = Settings()
        #expect(throws: SettingsError.unknownKey("nope")) { try SettingsCatalogue.set("nope", to: "1", in: &s) }
    }

    @Test("Booleans accept on/off/true/false/1/0")
    func boolParsing() throws {
        var s = Settings()
        for (text, expected) in [("on", true), ("off", false), ("true", true), ("false", false), ("1", true), ("0", false)] {
            try SettingsCatalogue.set("auto-discharge", to: text, in: &s)
            #expect(s.autoDischarge == expected)
        }
    }

    @Test("Critical floor is always below the 10% calibration discharge target (PID §8.3)")
    func floorBelowCalibration() throws {
        let d = try #require(SettingsCatalogue.descriptor("safety.critical-floor"))
        guard case .int(let range, _) = d.kind else { Issue.record("wrong kind"); return }
        #expect(range.upperBound < CalibrationPhase.dischargeTarget)
    }

    @Test("Effective limit floor depends on the backend: native path is 80–100 unless allowed below 80")
    func nativeFloor() {
        var s = Settings()
        s.limit = 60
        #expect(s.validateLimit(for: .nativeSteps([80, 85, 90, 95, 100])) == .unsupported(nearest: 80))
        #expect(s.validateLimit(for: .continuous) == .ok)
        s.limit = 82
        #expect(s.validateLimit(for: .nativeSteps([80, 85, 90, 95, 100])) == .unsupported(nearest: 80))
        s.limit = 85
        #expect(s.validateLimit(for: .nativeSteps([80, 85, 90, 95, 100])) == .ok)
    }
}
