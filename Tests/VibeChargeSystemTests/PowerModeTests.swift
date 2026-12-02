import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeSystem

// Synthetic `pmset` outputs (no identifiers). The first matches the layout seen on the reference machine.
private let customStandard = """
Battery Power:
 Sleep On Power Button 1
 lowpowermode         1
 standby              1
 hibernatemode        3
 displaysleep         2
 sleep                1
AC Power:
 Sleep On Power Button 1
 lowpowermode         0
 standby              1
 hibernatemode        3
 displaysleep         10
 sleep                0
"""
private let capStandard = """
Capabilities for AC Power:
 displaysleep
 disksleep
 sleep
 lowpowermode
"""
/// High Power Mode model (e.g. a 16" Max): `powermode` per source.
private let customHighPower = """
Battery Power:
 lowpowermode         0
 powermode            1
 displaysleep         2
AC Power:
 lowpowermode         0
 powermode            2
 displaysleep         10
"""
private let capHighPower = """
Capabilities for AC Power:
 displaysleep
 lowpowermode
 powermode
"""

/// TEST-ONLY runner: answers reads from fixtures and records every invocation. Never runs a process.
private final class FakeRunner: CommandRunning, @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var log: [[String]] = []
    let custom: String, cap: String
    var failStatus: Int32 = 0
    init(custom: String, cap: String) { self.custom = custom; self.cap = cap }
    func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        lock.withLock {
            log.append(arguments)
            if arguments == ["-g", "custom"] { return (0, custom) }
            if arguments == ["-g", "cap"] { return (0, cap) }
            return (failStatus, failStatus == 0 ? "" : "insufficient privileges")
        }
    }
    var writes: [[String]] { lock.withLock { log.filter { $0.first != "-g" } } }
}

@Suite("PMSetPowerModes")
struct PowerModeTests {
    @Test("parses sections and keys")
    func parse() {
        let s = PMSetPowerModes.parseCustom(customStandard)
        #expect(s.battery["lowpowermode"] == "1")
        #expect(s.ac["lowpowermode"] == "0")
        #expect(s.ac["displaysleep"] == "10")
    }

    @Test("standard model: low power per source, no high power")
    func readStandard() async {
        let st = await PMSetPowerModes(runner: FakeRunner(custom: customStandard, cap: capStandard)).read()
        #expect(st == PowerModeState(lowPowerOnBattery: true, lowPowerOnAdapter: false, supportsHighPower: false,
                                     energyModeBattery: .low, energyModeAdapter: .auto))
    }

    @Test("High Power Mode model: powermode decides")
    func readHighPower() async {
        let st = await PMSetPowerModes(runner: FakeRunner(custom: customHighPower, cap: capHighPower)).read()
        #expect(st == PowerModeState(lowPowerOnBattery: true, lowPowerOnAdapter: false, supportsHighPower: true,
                                     energyModeBattery: .low, energyModeAdapter: .high))
    }

    @Test("empty output → unknown state")
    func readEmpty() async {
        let st = await PMSetPowerModes(runner: FakeRunner(custom: "", cap: "")).read()
        #expect(st == PowerModeState(lowPowerOnBattery: nil, lowPowerOnAdapter: nil, supportsHighPower: false,
                                     energyModeBattery: nil, energyModeAdapter: nil))
    }

    @Test("command mapping", arguments: [
        (EnergyMode?.some(.low), EnergyMode?.some(.auto), false, [["-b", "lowpowermode", "1"], ["-c", "lowpowermode", "0"]]),
        (nil, .low, false, [["-c", "lowpowermode", "1"]]),
        (.auto, nil, true, [["-b", "powermode", "0"]]),
        (.low, .high, true, [["-b", "powermode", "1"], ["-c", "powermode", "2"]]),
        (nil, nil, true, []),
    ])
    func mapping(battery: EnergyMode?, adapter: EnergyMode?, hpm: Bool, expected: [[String]]) throws {
        #expect(try PMSetPowerModes.commands(battery: battery, adapter: adapter, supportsHighPower: hpm) == expected)
    }

    @Test("high on a model without High Power Mode is rejected before running anything")
    func highUnsupported() async {
        let runner = FakeRunner(custom: customStandard, cap: capStandard)
        await #expect(throws: PowerModeError.highPowerUnsupported) {
            try await PMSetPowerModes(runner: runner).apply(battery: .low, adapter: .high)
        }
        #expect(runner.writes.isEmpty)
    }

    @Test("apply runs pmset through the runner (fake) and reports failures")
    func apply() async throws {
        let runner = FakeRunner(custom: customHighPower, cap: capHighPower)
        try await PMSetPowerModes(runner: runner).apply(battery: .auto, adapter: .high)
        #expect(runner.writes == [["-b", "powermode", "0"], ["-c", "powermode", "2"]])
        let failing = FakeRunner(custom: customStandard, cap: capStandard)
        failing.failStatus = 1
        await #expect(throws: PowerModeError.self) { try await PMSetPowerModes(runner: failing).apply(battery: .low, adapter: nil) }
    }
}
