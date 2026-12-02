import Foundation
import Testing
@testable import VibeChargeCore
@testable import VibeChargeHardware

/// Test-only child that records calls and can fail.
private actor RecordingBackend: ChargeHardware {
    nonisolated let backendName: String
    nonisolated let limitCapability: Settings.LimitCapability
    nonisolated let enforces: ControlCapability
    private let fail: Bool
    private let log: CallLog
    struct Failure: Error {}

    init(_ name: String, enforces: ControlCapability, capability: Settings.LimitCapability = .continuous, fail: Bool = false, log: CallLog) {
        backendName = name; self.enforces = enforces; limitCapability = capability; self.fail = fail; self.log = log
    }
    func readTelemetry() async throws -> BatteryTelemetry { sampleTelemetry }
    func isMacOSCalibrationActive() async -> Bool { backendName == "native-mcl" }
    func hardwareLimit() async -> Int? { backendName == "native-mcl" ? 85 : nil }
    func apply(_ decision: PolicyDecision) async throws {
        await log.add("\(backendName).apply"); if fail { throw Failure() }
    }
    func restoreDefaults() async throws {
        await log.add("\(backendName).restore"); if fail { throw Failure() }
    }
    func warnings() async -> [String] { ["shared warning", "\(backendName) warning"] }
}

private actor CallLog {
    var calls: [String] = []
    func add(_ s: String) { calls.append(s) }
}

private let steps = [80, 85, 90, 95, 100]

@Suite("CompositeBackend")
struct CompositeBackendTests {
    @Test("this Mac: native target + SMC adapter/LED; enforces = union; steps kept")
    func thisMac() async throws {
        let native = SimulatedHardware(limitCapability: .nativeSteps(steps), enforces: [.targetLimit])
        let smc = FakeSMC.thisMac()
        let c = CompositeBackend(limit: native, smc: SMCChargeBackend(smc: smc, writesEnabled: true, telemetry: { sampleTelemetry }))
        #expect(c.backendName == "simulated+smc")
        #expect(c.enforces == [.targetLimit, .adapterDisable, .led])
        #expect(c.limitCapability == .nativeSteps(steps))

        try await c.apply(decision(.discharging, inhibit: true, adapterOff: true, target: 82, led: .orange))
        let got = try #require(await native.applied.last)
        #expect(got.targetLimit == 82)                         // native quantises itself (nearest)
        #expect(!got.chargingInhibited && !got.adapterDisabled && got.led == .system) // not routed to native
        #expect(smc.writtenDescriptions == ["CHIE=08", "ACLC=04"])
    }

    @Test("with an SMC inhibit, the limit is continuous and the native target rounds up")
    func inhibitHoldsLimit() async throws {
        let native = SimulatedHardware(limitCapability: .nativeSteps(steps), enforces: [.targetLimit])
        let smc = FakeSMC.macOS26()
        let c = CompositeBackend(limit: native, smc: SMCChargeBackend(smc: smc, writesEnabled: true, telemetry: { sampleTelemetry }))
        #expect(c.limitCapability == .continuous)
        #expect(c.enforces == [.targetLimit, .chargeInhibit, .adapterDisable, .led])
        for (target, expected) in [(82, 85), (80, 80), (60, 80), (96, 100), (100, 100)] {
            #expect(c.routed(decision(inhibit: true, target: target)).limit.targetLimit == expected)
        }
        try await c.apply(decision(.pause, inhibit: true, target: 72, led: .green))
        #expect(await native.applied.last?.targetLimit == 80)
        #expect(smc.writtenDescriptions == ["CHTE=01000000", "ACLC=03"])
    }

    @Test("read-only children → read-only composite")
    func readOnly() {
        let c = CompositeBackend(limit: SimulatedHardware(limitCapability: .nativeSteps(steps), enforces: []),
                                 smc: SMCChargeBackend(smc: FakeSMC.thisMac(), writesEnabled: false))
        #expect(c.enforces.isEmpty)
        #expect(!c.canControl)
    }

    @Test("restore calls every child, SMC first, even when one fails; warnings merged")
    func restoreAll() async throws {
        let log = CallLog()
        let c = CompositeBackend(limit: RecordingBackend("native-mcl", enforces: [.targetLimit], log: log),
                                 smc: RecordingBackend("smc", enforces: [.adapterDisable], fail: true, log: log))
        await #expect(throws: (any Error).self) { try await c.restoreDefaults() }
        await #expect(throws: (any Error).self) { try await c.apply(decision()) }
        #expect(await log.calls == ["smc.restore", "native-mcl.restore", "smc.apply", "native-mcl.apply"])
        #expect(await c.warnings() == ["shared warning", "native-mcl warning", "smc warning"])
        #expect(await c.hardwareLimit() == 85)
        #expect(await c.isMacOSCalibrationActive())
    }
}

@Suite("HardwareFactory.plan")
struct HardwareFactoryTests {
    private func probe(_ smc: FakeSMC?, native: Bool, intel: Bool = false) -> HardwareProbe {
        HardwareProbe(nativeLimit: native, smcKeys: smc.map { SMCKeyProfile.probe($0) } ?? SMCKeyProfile(),
                      isIntel: intel, smcAvailable: smc != nil)
    }

    @Test("this Mac (macOS 27, MCL + CHIE + ACLC) → native+SMC, native steps")
    func thisMac() {
        let p = HardwareFactory.plan(probe(.thisMac(), native: true), writesEnabled: true)
        #expect(p.kind == .nativePlusSMC)
        #expect(p.enforces == [.targetLimit, .adapterDisable, .led])
        #expect(!p.limitCapabilityIsContinuous)
    }

    @Test("writes disabled → same backend, enforces nothing")
    func writesDisabled() {
        let p = HardwareFactory.plan(probe(.thisMac(), native: true), writesEnabled: false)
        #expect(p.kind == .nativePlusSMC)
        #expect(p.enforces.isEmpty)
        #expect(p.available == [.targetLimit, .adapterDisable, .led])
    }

    @Test("macOS 26 (MCL + CHTE) → native+SMC, continuous")
    func macOS26() {
        let p = HardwareFactory.plan(probe(.macOS26(), native: true), writesEnabled: true)
        #expect(p.kind == .nativePlusSMC)
        #expect(p.enforces == [.targetLimit, .chargeInhibit, .adapterDisable, .led])
        #expect(p.limitCapabilityIsContinuous)
    }

    @Test("macOS 26 key set without the native limit → SMC only")
    func macOS26NoNative() {
        let p = HardwareFactory.plan(probe(.macOS26(), native: false), writesEnabled: true)
        #expect(p.kind == .smc)
        #expect(p.enforces == [.chargeInhibit, .adapterDisable, .led])
    }

    @Test("legacy (CH0B/CH0C, before macOS 26.4) → SMC")
    func legacy() {
        let p = HardwareFactory.plan(probe(.legacy(), native: false), writesEnabled: true)
        #expect(p.kind == .smc)
        #expect(p.enforces == [.chargeInhibit, .adapterDisable, .led])
    }

    @Test("Intel (BCLM + CH0I) → Intel backend")
    func intel() {
        let p = HardwareFactory.plan(probe(.intel(), native: false, intel: true), writesEnabled: true)
        #expect(p.kind == .intelBCLM)
        #expect(p.enforces == [.targetLimit, .adapterDisable])
        let noCH0I = HardwareFactory.plan(probe(.intel(ch0i: false), native: false, intel: true), writesEnabled: true)
        #expect(noCH0I.enforces == [.targetLimit])
    }

    @Test("native only, no SMC control keys → native")
    func nativeOnly() {
        let p = HardwareFactory.plan(probe(FakeSMC([:]), native: true), writesEnabled: true)
        #expect(p.kind == .native && p.enforces == [.targetLimit])
    }

    @Test("nothing → read-only")
    func nothing() {
        #expect(HardwareFactory.plan(probe(nil, native: false), writesEnabled: true).kind == .readOnly)
        #expect(HardwareFactory.plan(probe(FakeSMC([:]), native: false), writesEnabled: true).enforces.isEmpty)
    }

    @Test("real probe of this Mac with writes disabled is read-only (no writes possible)")
    func realReadOnly() async {
        let hw = HardwareFactory.make(writesEnabled: false)
        #expect(hw.enforces.isEmpty)
        #expect(!SMCWriteGate.isEnabled)
    }
}

@Suite("NativeLimitBackend.quantiseUp")
struct QuantiseUpTests {
    @Test(arguments: [(50, 80), (80, 80), (81, 85), (99, 100), (100, 100), (120, 100)])
    func up(value: Int, expected: Int) {
        #expect(NativeLimitBackend.quantiseUp(value, steps: steps) == expected)
    }
}
