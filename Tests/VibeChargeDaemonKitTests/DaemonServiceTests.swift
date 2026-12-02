import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeDaemonKit

private let admin = CallerInfo(uid: 501, userName: "alice", isAdmin: true, sshClient: "192.0.2.10")
private let standard = CallerInfo(uid: 502, userName: "bob", isAdmin: false)
private let root = CallerInfo(uid: 0, userName: "root", isAdmin: true)

private func makeService(percent: Int = 72, capability: Settings.LimitCapability = .continuous,
                         settings: Settings = Settings()) async -> (DaemonService, SimulatedHardware) {
    let hw = SimulatedHardware(limitCapability: capability)
    await hw.set(percent: percent)
    let svc = DaemonService(hardware: hw, store: MemorySettingsStore(settings), clock: { Date(timeIntervalSince1970: 1_800_000_000) })
    return (svc, hw)
}

private func failureCode(_ r: DaemonResponse) -> VChargeExitCode? {
    if case .failure(let f) = r { return f.code }
    return nil
}

@Suite("DaemonService")
struct DaemonServiceTests {
    @Test func statusReflectsPolicy() async throws {
        let (svc, _) = await makeService(percent: 72)
        let client = InProcessClient(service: svc, caller: standard)
        guard case .status(let s) = try await client.send(.status) else { Issue.record("expected status"); return }
        #expect(s.schema == 1)
        #expect(s.state == .charging)
        #expect(s.limit == 80)
        #expect(s.battery.percent == 72)
        #expect(s.daemon.backend == "simulated")
    }

    @Test func readsAreOpenToEveryone() async throws {
        let (svc, _) = await makeService()
        let client = InProcessClient(service: svc, caller: standard)
        #expect(failureCode(try await client.send(.configList)) == nil)
        #expect(failureCode(try await client.send(.configGet(key: "limit"))) == nil)
    }

    @Test func writesNeedAdminOrRootOrAllowList() async throws {
        let (svc, _) = await makeService()
        #expect(failureCode(try await InProcessClient(service: svc, caller: standard).send(.setLimit(70))) == .permissionDenied)
        #expect(failureCode(try await InProcessClient(service: svc, caller: admin).send(.setLimit(70))) == nil)
        #expect(failureCode(try await InProcessClient(service: svc, caller: root).send(.setLimit(75))) == nil)

        _ = try await InProcessClient(service: svc, caller: admin).send(.configSet(key: "security.allowed-users", value: "bob"))
        #expect(failureCode(try await InProcessClient(service: svc, caller: standard).send(.setLimit(65))) == nil)
    }

    @Test func requireSudoBlocksAdmins() async throws {
        var s = Settings(); s.securityRequireSudo = true
        let (svc, _) = await makeService(settings: s)
        #expect(failureCode(try await InProcessClient(service: svc, caller: admin).send(.setLimit(70))) == .permissionDenied)
        #expect(failureCode(try await InProcessClient(service: svc, caller: root).send(.setLimit(70))) == nil)
    }

    @Test func nativeBackendRejectsUnsupportedLimits() async throws {
        let (svc, _) = await makeService(capability: .nativeSteps([80, 85, 90, 95, 100]))
        let c = InProcessClient(service: svc, caller: admin)
        let r = try await c.send(.setLimit(60))
        #expect(failureCode(r) == .unsupported)
        if case .failure(let f) = r { #expect(f.message.contains("nearest: 80%")) }
        #expect(failureCode(try await c.send(.setLimit(85))) == nil)
    }

    @Test func invalidValueIsUsageError() async throws {
        let (svc, _) = await makeService()
        let c = InProcessClient(service: svc, caller: admin)
        #expect(failureCode(try await c.send(.setLimit(5))) == .usage)
        #expect(failureCode(try await c.send(.configSet(key: "nope", value: "1"))) == .usage)
    }

    @Test func dischargePreconditionAndFlow() async throws {
        let (svc, hw) = await makeService(percent: 72)
        let c = InProcessClient(service: svc, caller: admin)
        #expect(failureCode(try await c.send(.discharge(to: nil))) == .preconditionFailed, "limit 80 ≥ 72")
        #expect(failureCode(try await c.send(.discharge(to: 50))) == nil)
        guard case .status(let s) = try await c.send(.status) else { Issue.record("status"); return }
        #expect(s.state == .discharging && s.limit == 50 && !s.adapter.enabled)
        let last = await hw.applied.last
        #expect(last?.adapterDisabled == true)
    }

    @Test func pauseAndResume() async throws {
        let (svc, _) = await makeService(percent: 63)
        let c = InProcessClient(service: svc, caller: admin)
        #expect(failureCode(try await c.send(.resume)) == .preconditionFailed)
        _ = try await c.send(.pause)
        guard case .value(let v) = try await c.send(.configGet(key: "limit")) else { Issue.record("value"); return }
        #expect(v.value == .int(63))
        _ = try await c.send(.resume)
        guard case .value(let v2) = try await c.send(.configGet(key: "limit")) else { Issue.record("value"); return }
        #expect(v2.value == .int(80))
    }

    @Test func macOSCalibrationLocksCalibrationCommands() async throws {
        let (svc, hw) = await makeService()
        await hw.set(macOSCalibration: true)
        await svc.tick()
        let c = InProcessClient(service: svc, caller: admin)
        #expect(failureCode(try await c.send(.calibrate(start: true))) == .locked)
    }

    @Test func importDryRunChangesNothing() async throws {
        let (svc, _) = await makeService()
        let c = InProcessClient(service: svc, caller: admin)
        _ = try await c.send(.configImport(settings: ["limit": .int(70), "heat.enabled": .bool(true)], dryRun: true))
        guard case .value(let v) = try await c.send(.configGet(key: "limit")) else { Issue.record("value"); return }
        #expect(v.value == .int(80))
        #expect(failureCode(try await c.send(.configImport(settings: ["limit": .int(7)], dryRun: true))) == .usage)
    }

    @Test func auditLogRecordsCallerAndSSHClient() async throws {
        let (svc, _) = await makeService()
        let c = InProcessClient(service: svc, caller: admin)
        _ = try await c.send(.setLimit(70))
        guard case .events(let ev) = try await c.send(.events(limit: 10)) else { Issue.record("events"); return }
        let cmd = try #require(ev.last { $0.kind == "command" })
        #expect(cmd.uid == 501 && cmd.sshClient == "192.0.2.10")
    }

    @Test func shutdownRestoresDefaults() async {
        let (svc, hw) = await makeService()
        await svc.shutdown()
        #expect(await hw.restoreCount == 1)
    }

    @Test func malformedRequestIsUsageError() async throws {
        let (svc, _) = await makeService()
        let reply = await svc.handle(data: Data("{\"bogus\":1}".utf8), caller: admin)
        let r = try VChargeJSON.decoder().decode(DaemonResponse.self, from: reply)
        #expect(failureCode(r) == .usage)
    }
}

@Suite("Settings persistence")
struct SettingsStoreTests {
    @Test func fileStoreRoundTripsAndIgnoresUnknownKeys() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vcharge-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileSettingsStore(url: dir.appendingPathComponent("config.json"))
        #expect(store.load() == Settings(), "missing file → defaults")
        var s = Settings(); s.limit = 70; s.sailingEnabled = true; s.securityAllowedUsers = ["bob"]
        try store.save(s)
        #expect(store.load() == s)

        // Forward compatibility: unknown keys ignored, invalid values fall back to defaults.
        try Data(#"{"limit": 75, "future.key": true, "heat.max-temp": 999}"#.utf8).write(to: store.url)
        let loaded = store.load()
        #expect(loaded.limit == 75 && loaded.heatMaxTempC == 35)
    }
}
