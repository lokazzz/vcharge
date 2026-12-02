import Foundation
import Testing
@testable import VibeChargeCore
@testable import VibeChargeHardware

@Suite("SMCKeyProfile probing")
struct SMCKeyProfileTests {
    @Test("this Mac (macOS 27): CHIE + ACLC, no inhibit")
    func thisMac() {
        let p = SMCKeyProfile.probe(FakeSMC.thisMac())
        #expect(p == SMCKeyProfile(inhibit: nil, adapter: .chie, led: true, bclm: false, ch0i: false))
        #expect(p.smcCapabilities == [.adapterDisable, .led])
        #expect(!p.smcCapabilities.contains(.chargeInhibit))
    }

    @Test("macOS 26 firmware: CHTE preferred")
    func macOS26() {
        let p = SMCKeyProfile.probe(FakeSMC.macOS26())
        #expect(p.inhibit == .chte && p.adapter == .chie && p.led)
        #expect(p.smcCapabilities == [.chargeInhibit, .adapterDisable, .led])
    }

    @Test("legacy firmware: CH0B+CH0C and CH0I")
    func legacy() {
        let p = SMCKeyProfile.probe(FakeSMC.legacy())
        #expect(p.inhibit == .ch0bc && p.adapter == .ch0i && p.ch0i)
    }

    @Test("CH0B without CH0C is not an inhibit method")
    func halfLegacy() {
        let p = SMCKeyProfile.probe { $0.name == "CH0B" }
        #expect(p.inhibit == nil)
    }

    @Test("Intel: BCLM")
    func intel() {
        let p = SMCKeyProfile.probe(FakeSMC.intel())
        #expect(p.bclm && p.ch0i && p.inhibit == nil && !p.led)
    }

    @Test("CH0J is used when CHIE is absent")
    func ch0j() {
        #expect(SMCKeyProfile.probe { ["CH0J", "CH0I"].contains($0.name) }.adapter == .ch0j)
    }

    @Test("LED bytes")
    func ledBytes() {
        #expect(SMCKeyProfile.ledByte(.system) == 0x00)
        #expect(SMCKeyProfile.ledByte(.green) == 0x03)
        #expect(SMCKeyProfile.ledByte(.orange) == 0x04)
        #expect(SMCKeyProfile.ledByte(.orangeBlink) == 0x04)
        #expect(SMCKeyProfile.ledByte(.off) == 0x01)
    }
}

@Suite("SMCChargeBackend")
struct SMCChargeBackendTests {
    private func backend(_ smc: FakeSMC, writes: Bool = true) -> SMCChargeBackend {
        SMCChargeBackend(smc: smc, writesEnabled: writes, telemetry: { sampleTelemetry })
    }

    @Test("read-only when writes are disabled: nothing is written, restore is a no-op")
    func readOnly() async throws {
        let smc = FakeSMC.macOS26()
        let b = backend(smc, writes: false)
        #expect(b.enforces.isEmpty)
        #expect(b.available == [.chargeInhibit, .adapterDisable, .led])
        try await b.apply(decision(.discharging, inhibit: true, adapterOff: true, led: .orange))
        try await b.restoreDefaults()
        #expect(smc.writes.isEmpty)
    }

    @Test("this Mac: inhibit is ignored (no key), adapter and LED are written")
    func thisMacMapping() async throws {
        let smc = FakeSMC.thisMac()
        let b = backend(smc)
        #expect(b.enforces == [.adapterDisable, .led])
        try await b.apply(decision(.pause, inhibit: true, led: .green))
        #expect(smc.writtenDescriptions == []) // CHIE already 00, ACLC already 03 → nothing to do
        try await b.apply(decision(.discharging, inhibit: true, adapterOff: true, led: .orange))
        #expect(smc.writtenDescriptions == ["CHIE=08", "ACLC=04"])
    }

    /// Every combination of (inhibit, adapterOff) on the macOS 26 key set, from a clean state.
    @Test("macOS 26: every decision combination → expected writes and order",
          arguments: [(false, false), (true, false), (false, true), (true, true)])
    func combinations(inhibit: Bool, adapterOff: Bool) async throws {
        let smc = FakeSMC.macOS26()
        let b = backend(smc)
        try await b.apply(decision(inhibit: inhibit, adapterOff: adapterOff))
        var expected: [String] = []
        if adapterOff {
            if inhibit { expected.append("CHTE=01000000") }
            expected.append("CHIE=08")
        } else if inhibit {
            expected.append("CHTE=01000000")
        }
        #expect(smc.writtenDescriptions == expected)
        #expect(smc.value("CHTE") == (inhibit ? [1, 0, 0, 0] : [0, 0, 0, 0]))
        #expect(smc.value("CHIE") == [adapterOff ? 0x08 : 0x00])
    }

    @Test("pure step order: adapter first when re-enabling, inhibit first when disabling")
    func stepOrder() {
        let b = backend(FakeSMC.legacy())
        #expect(b.chargingSteps(for: decision(inhibit: true, adapterOff: true)).map(\.description) == ["CH0B=02", "CH0C=02", "CH0I=01"])
        #expect(b.chargingSteps(for: decision(inhibit: false, adapterOff: false)).map(\.description) == ["CH0I=00", "CH0B=00", "CH0C=00"])
        #expect(b.chargingSteps(for: decision(inhibit: true, adapterOff: false)).map(\.description) == ["CH0I=00", "CH0B=02", "CH0C=02"])
    }

    @Test("legacy: end of discharge re-enables the adapter before releasing the inhibit")
    func legacyTransition() async throws {
        let smc = FakeSMC.legacy()
        let b = backend(smc)
        try await b.apply(decision(.discharging, inhibit: true, adapterOff: true))
        #expect(smc.writtenDescriptions == ["CH0B=02", "CH0C=02", "CH0I=01"])
        smc.clearWrites()
        try await b.apply(decision(.charging, inhibit: false, adapterOff: false))
        #expect(smc.writtenDescriptions == ["CH0I=00", "CH0B=00", "CH0C=00"])
    }

    @Test("idempotent: the same decision twice writes once")
    func idempotent() async throws {
        let smc = FakeSMC.macOS26()
        let b = backend(smc)
        let d = decision(.pause, inhibit: true, led: .green)
        try await b.apply(d)
        try await b.apply(d)
        try await b.apply(d)
        #expect(smc.writtenDescriptions == ["CHTE=01000000", "ACLC=03"])
    }

    @Test("reconciles with the hardware: an external change is corrected on the next apply")
    func reconciles() async throws {
        let smc = FakeSMC.macOS26()
        let b = backend(smc)
        let d = decision(.pause, inhibit: true)
        try await b.apply(d)
        smc.set("CHTE", [0, 0, 0, 0]) // e.g. reset by sleep or another tool
        smc.clearWrites()
        try await b.apply(d)
        #expect(smc.writtenDescriptions == ["CHTE=01000000"])
    }

    @Test("read-back mismatch on a charging key throws")
    func readBackMismatch() async throws {
        let smc = FakeSMC.thisMac()
        smc.stuck = ["CHIE"]
        let b = backend(smc)
        await #expect(throws: SMCBackendError.readBackMismatch(key: "CHIE", expected: [0x08], actual: [0x00])) {
            try await b.apply(decision(.discharging, inhibit: true, adapterOff: true))
        }
    }

    @Test("LED read-back mismatch is a warning, not an error")
    func ledMismatchWarns() async throws {
        let smc = FakeSMC.thisMac()
        smc.stuck = ["ACLC"]
        let b = backend(smc)
        try await b.apply(decision(.discharging, adapterOff: true, led: .orange))
        #expect(smc.value("CHIE") == [0x08])
        #expect(await b.warnings().contains { $0.contains("MagSafe LED") })
        smc.stuck = []
        try await b.apply(decision(.discharging, adapterOff: true, led: .orange))
        #expect(!(await b.warnings().contains { $0.contains("MagSafe LED") }))
    }

    @Test("LED .system is written only to hand back an LED we own")
    func ledSystemHandBack() async throws {
        let smc = FakeSMC.thisMac() // ACLC = 03, driven by macOS
        let b = backend(smc)
        try await b.apply(decision(led: .system))
        #expect(smc.writes.isEmpty)
        try await b.apply(decision(led: .orange))
        try await b.apply(decision(led: .system))
        #expect(smc.writtenDescriptions == ["ACLC=04", "ACLC=00"])
        smc.set("ACLC", [0x03]) // macOS drives it again
        try await b.apply(decision(led: .system))
        #expect(smc.writtenDescriptions.count == 2)
    }

    @Test("LED colours: orange-blink maps to orange, off to 01")
    func ledColours() async throws {
        let smc = FakeSMC.thisMac()
        let b = backend(smc)
        try await b.apply(decision(led: .orangeBlink))
        try await b.apply(decision(led: .off))
        try await b.apply(decision(led: .green))
        #expect(smc.writtenDescriptions == ["ACLC=04", "ACLC=01", "ACLC=03"])
    }

    @Test("restore: adapter on, inhibit off, LED to system, in that order, even when already in that state")
    func restoreOrder() async throws {
        let smc = FakeSMC.macOS26()
        let b = backend(smc)
        try await b.restoreDefaults()
        #expect(smc.writtenDescriptions == ["CHIE=00", "CHTE=00000000", "ACLC=00"])
        let legacy = FakeSMC.legacy()
        try await backend(legacy).restoreDefaults()
        #expect(legacy.writtenDescriptions == ["CH0I=00", "CH0B=00", "CH0C=00", "ACLC=00"])
        let mine = FakeSMC.thisMac()
        try await backend(mine).restoreDefaults()
        #expect(mine.writtenDescriptions == ["CHIE=00", "ACLC=00"])
    }

    @Test("restore attempts every key even when one fails, then throws")
    func restoreContinuesOnFailure() async throws {
        let smc = FakeSMC.macOS26()
        smc.failingWrites = ["CHIE"]
        let b = backend(smc)
        await #expect(throws: SMCBackendError.self) { try await b.restoreDefaults() }
        #expect(smc.writtenDescriptions == ["CHTE=00000000", "ACLC=00"])
    }

    @Test("wrong-length writes are rejected like the real SMC")
    func sizeChecked() {
        let smc = FakeSMC.macOS26()
        #expect(throws: SMCError.sizeMismatch(expected: 4, got: 1)) { try smc.write("CHTE", bytes: [1]) }
    }

    @Test("telemetry adds the SMC battery temperature")
    func temperature() async throws {
        let t = try await backend(FakeSMC.thisMac()).readTelemetry()
        #expect(t.temperatureC == 31.0)
        #expect(t.percent == 70)
    }
}

@Suite("IntelBCLMBackend")
struct IntelBCLMBackendTests {
    private func backend(_ smc: FakeSMC, writes: Bool = true, reset: Bool = false) throws -> IntelBCLMBackend {
        let b = IntelBCLMBackend(smc: smc, writesEnabled: writes, resetsLimitOnRestore: reset, telemetry: { sampleTelemetry })
        return try #require(b)
    }

    @Test("absent without BCLM")
    func absent() {
        #expect(IntelBCLMBackend(smc: FakeSMC.thisMac(), writesEnabled: true) == nil)
    }

    @Test("capabilities: target limit, plus adapter disable with CH0I")
    func capabilities() throws {
        #expect(try backend(.intel()).enforces == [.targetLimit, .adapterDisable])
        #expect(try backend(.intel(ch0i: false)).enforces == [.targetLimit])
        #expect(try backend(.intel(), writes: false).enforces == [])
        #expect(try backend(.intel()).persistsLimit)
    }

    @Test("writes the limit once, clamps to 20…100, reads back the hardware limit")
    func limit() async throws {
        let smc = FakeSMC.intel()
        let b = try backend(smc)
        try await b.apply(decision(target: 80))
        try await b.apply(decision(target: 80))
        #expect(smc.writtenDescriptions == ["BCLM=50"]) // 80 = 0x50; CH0I already 00
        #expect(await b.hardwareLimit() == 80)
        try await b.apply(decision(.calibration, adapterOff: true, target: 10))
        #expect(smc.value("BCLM") == [20])
        #expect(smc.value("CH0I") == [0x01])
        #expect(IntelBCLMBackend.bclmValue(for: 150) == 100)
    }

    @Test("discharge order: limit then adapter off; end: adapter on then limit")
    func order() throws {
        let b = try backend(.intel())
        #expect(b.steps(for: decision(adapterOff: true, target: 60)).map(\.description) == ["BCLM=3c", "CH0I=01"])
        #expect(b.steps(for: decision(adapterOff: false, target: 60)).map(\.description) == ["CH0I=00", "BCLM=3c"])
    }

    @Test("restore keeps the persistent BCLM (PID §8.1) and re-enables the adapter")
    func restoreKeepsLimit() async throws {
        let smc = FakeSMC.intel(bclm: 80)
        try await backend(smc).restoreDefaults()
        #expect(smc.writtenDescriptions == ["CH0I=00"])
        #expect(smc.value("BCLM") == [80])
    }

    @Test("restore resets BCLM to 100 when configured; resetFirmwareLimit for the uninstaller")
    func restoreResets() async throws {
        let smc = FakeSMC.intel(bclm: 80)
        try await backend(smc, reset: true).restoreDefaults()
        #expect(smc.writtenDescriptions == ["CH0I=00", "BCLM=64"])
        let smc2 = FakeSMC.intel(bclm: 70)
        try await backend(smc2).resetFirmwareLimit()
        #expect(smc2.value("BCLM") == [100])
    }

    @Test("BCLM read-back mismatch throws")
    func mismatch() async throws {
        let smc = FakeSMC.intel()
        smc.stuck = ["BCLM"]
        let b = try backend(smc)
        await #expect(throws: SMCBackendError.readBackMismatch(key: "BCLM", expected: [80], actual: [100])) {
            try await b.apply(decision(target: 80))
        }
    }
}
