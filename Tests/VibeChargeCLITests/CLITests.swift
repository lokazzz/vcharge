import Foundation
import Testing
import VibeChargeCore
import VibeChargeDaemonKit
@testable import VibeChargeCLI

/// Captures stdout/stderr of one CLI invocation.
private final class Capture: @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var out: [String] = [], err: [String] = []
    func o(_ s: String) { lock.withLock { out.append(s) } }
    func e(_ s: String) { lock.withLock { err.append(s) } }
    var stdout: String { lock.withLock { out.joined(separator: "\n") } }
    var stderr: String { lock.withLock { err.joined(separator: "\n") } }
}

private struct Harness {
    let service: DaemonService
    let hardware: SimulatedHardware
    var caller = CallerInfo(uid: 501, userName: "alice", isAdmin: true)

    init(percent: Int = 72, capability: Settings.LimitCapability = .continuous) async {
        hardware = SimulatedHardware(limitCapability: capability)
        await hardware.set(percent: percent)
        service = DaemonService(hardware: hardware, store: MemorySettingsStore(),
                                clock: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    func run(_ args: String...) async -> (code: Int32, out: String, err: String) { await run(args) }

    func run(_ args: [String]) async -> (code: Int32, out: String, err: String) {
        let cap = Capture()
        let client = InProcessClient(service: service, caller: caller)
        let ctx = CLIContext(makeClient: { client }, stdout: cap.o, stderr: cap.e, isTTY: false)
        let code = await CLIContext.$current.withValue(ctx) { await VCharge.run(arguments: args) }
        return (code, cap.stdout, cap.stderr)
    }
}

private struct Unreachable: DaemonClient {
    func send(_ request: DaemonRequest) async throws -> DaemonResponse {
        throw DaemonFailure(.daemonUnreachable, "cannot reach the VibeCharge daemon")
    }
}

@Suite("vcharge CLI")
struct CLITests {
    @Test func statusHuman() async {
        let h = await Harness()
        let r = await h.run("status")
        #expect(r.code == 0)
        #expect(r.out.contains("State          charging  (limit 80%)"))
        #expect(r.out.contains("72% (hardware 70%)"))
    }

    @Test("status --json matches schema 1 and decodes back")
    func statusJSON() async throws {
        let h = await Harness()
        let r = await h.run("status", "--json")
        #expect(r.code == 0)
        let s = try VChargeJSON.decoder().decode(StatusSnapshot.self, from: Data(r.out.utf8))
        #expect(s.schema == 1 && s.state == .charging && s.limit == 80)
        // Stable top-level contract for scripts.
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any])
        for key in ["schema", "state", "limit", "battery", "adapter", "health", "macosCalibration", "heatProtection", "sleep", "daemon", "warnings"] {
            #expect(obj[key] != nil, "missing \(key)")
        }
    }

    @Test func stateIsBareWordForScripts() async {
        let h = await Harness(percent: 90)
        let r = await h.run("state")
        #expect(r.out == "pause")
    }

    @Test func limitSetAndGet() async {
        let h = await Harness()
        #expect(await h.run("limit", "set", "70").out == "charge limit set to 70%")
        #expect(await h.run("limit").out == "70")
        #expect(await h.run("limit", "get", "--json").out.contains(#""value":70"#))
    }

    @Test("Exit codes follow PID §6.6", arguments: [
        (["limit", "set", "5"], Int32(2)),               // out of range → usage
        (["config", "set", "nope", "1"], Int32(2)),     // unknown key → usage
        (["sleep", "prevent", "soon"], Int32(2)),       // validation → 2, not 64
        (["discharge"], Int32(6)),                      // limit 80 ≥ 72 → precondition
        (["resume"], Int32(6)),
    ])
    func exitCodes(args: [String], expected: Int32) async {
        let h = await Harness()
        let code = await h.run(args).code
        #expect(code == expected, "\(args)")
    }

    @Test func permissionDeniedIsExit4() async {
        var h = await Harness()
        h.caller = CallerInfo(uid: 502, userName: "bob", isAdmin: false)
        let r = await h.run("limit", "set", "70")
        #expect(r.code == 4 && r.err.contains("permission denied"))
        #expect(await h.run("status").code == 0, "reads stay open")
    }

    @Test func unsupportedOnNativeBackendIsExit5() async {
        let h = await Harness(capability: .nativeSteps([80, 85, 90, 95, 100]))
        let r = await h.run("limit", "set", "60")
        #expect(r.code == 5 && r.err.contains("nearest: 80%"))
    }

    @Test func lockedDuringMacOSCalibrationIsExit7() async {
        let h = await Harness()
        await h.hardware.set(macOSCalibration: true)
        await h.service.tick()
        #expect(await h.run("calibrate", "start").code == 7)
        #expect(await h.run("calibrate").out.contains("macOS is forcing"))
    }

    @Test func daemonUnreachableIsExit3WithJSONError() async {
        let cap = Capture()
        let ctx = CLIContext(makeClient: { Unreachable() }, stdout: cap.o, stderr: cap.e, isTTY: false)
        let code = await CLIContext.$current.withValue(ctx) { await VCharge.run(arguments: ["status", "--json"]) }
        #expect(code == 3)
        #expect(cap.stdout.contains(#""code":3"#))
        #expect(cap.stderr.contains("cannot reach"))
    }

    @Test func errorsGoToStderrNotStdout() async {
        let h = await Harness()
        let r = await h.run("config", "set", "nope", "1")
        #expect(r.out.isEmpty && !r.err.isEmpty)
    }

    @Test func dischargeThenStatus() async {
        let h = await Harness(percent: 90)
        #expect(await h.run("discharge", "--to", "60").code == 0)
        #expect(await h.run("state").out == "discharging")
        #expect(await h.run("discharge", "stop").code == 0)
        #expect(await h.run("state").out == "pause")
    }

    @Test func sugarCommandsWriteCatalogueKeys() async {
        let h = await Harness()
        _ = await h.run("sailing", "enable", "--interval", "10")
        _ = await h.run("heat", "enable", "--max-temp", "38")
        let list = await h.run("config", "list").out
        #expect(list.contains("sailing.enabled") && list.contains("sailing.interval"))
        #expect(await h.run("config", "get", "sailing.interval").out == "10")
        #expect(await h.run("config", "get", "heat.max-temp").out == "38")
    }

    @Test func exportOmitsSecurityKeysByDefault() async {
        let h = await Harness()
        let r = await h.run("config", "export")
        #expect(r.out.contains("\"limit\"") && !r.out.contains("security."))
        #expect(await h.run("config", "export", "--include-security").out.contains("security.require-sudo"))
    }

    @Test("Duration parsing", arguments: [("30m", 1800), ("1h", 3600), ("1h30m", 5400), ("90s", 90), ("45", 2700)])
    func durations(text: String, seconds: Int) {
        #expect(CLI.parseDuration(text) == .some(seconds))
    }

    @Test func foreverDuration() {
        #expect(CLI.parseDuration("forever") == .some(nil))
        #expect(CLI.parseDuration("soon") == nil)
    }
}
