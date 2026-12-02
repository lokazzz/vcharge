import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeDaemonKit

private let admin = CallerInfo(uid: 501, userName: "tester", isAdmin: true)

actor FakeSleep: SleepAssertionControlling {
    var system = false, display = false, systemChanges = 0
    func setPreventSystemSleep(_ on: Bool, reason: String) { if on != system { systemChanges += 1 }; system = on }
    func setPreventDisplaySleep(_ on: Bool, reason: String) { display = on }
    var isPreventingSystemSleep: Bool { system }
}

actor FakePowerModes: PowerModeControlling {
    var applied: [(EnergyMode?, EnergyMode?)] = []
    let supportsHigh: Bool
    init(supportsHigh: Bool = false) { self.supportsHigh = supportsHigh }
    func read() -> PowerModeState {
        PowerModeState(lowPowerOnBattery: false, lowPowerOnAdapter: false, supportsHighPower: supportsHigh, energyModeBattery: nil, energyModeAdapter: nil)
    }
    func apply(battery: EnergyMode?, adapter: EnergyMode?) { applied.append((battery, adapter)) }
}

actor FakeHistory: HistoryRecording {
    var recorded = 0, pruned = 0
    func record(_ telemetry: BatteryTelemetry, at date: Date) { recorded += 1 }
    func query(_ metric: HistoryMetric, since: Date, until: Date, maxPoints: Int) -> HistorySeries {
        HistorySeries(metric: metric, points: [HistoryPoint(date: since, value: Double(maxPoints))])
    }
    func prune(now: Date) { pruned += 1 }
}

struct FakeEnergy: EnergyMonitoring {
    func apps(threshold: AppsThreshold, includeBackground: Bool) -> [EnergyApp] {
        [EnergyApp(pid: 42, name: threshold.rawValue, bundleID: nil, energyImpact: 9, isBackground: includeBackground)]
    }
}

actor FakeTokens: APITokenManaging {
    var tokens: [APITokenInfo] = []
    func list() -> [APITokenInfo] { tokens }
    func create(name: String, readOnly: Bool) -> String { tokens.append(APITokenInfo(name: name, readOnly: readOnly, created: Date(timeIntervalSince1970: 0))); return "vct_secret" }
    func revoke(name: String) { tokens.removeAll { $0.name == name } }
    func certificateFingerprint() -> String? { "AB:CD" }
}

private func make(enforces: ControlCapability = [.targetLimit], services: DaemonServices) async -> (DaemonService, InProcessClient) {
    let hw = SimulatedHardware(limitCapability: .nativeSteps([80, 85, 90, 95, 100]), enforces: enforces)
    await hw.set(percent: 70)
    let svc = DaemonService(hardware: hw, store: MemorySettingsStore(), services: services)
    return (svc, InProcessClient(service: svc, caller: admin))
}

@Suite("Daemon OS services")
struct ServicesTests {
    @Test("Sleep control works through the sleep service even when the hardware has no sleep capability")
    func sleepViaService() async throws {
        let sleep = FakeSleep()
        let (_, c) = await make(services: DaemonServices(sleep: sleep))
        #expect(try await c.send(.preventSleep(seconds: nil)) == .ok(message: "sleep prevented indefinitely"))
        #expect(await sleep.system == true)
        _ = try await c.send(.allowSleep)
        #expect(await sleep.system == false)
        guard case .status(let s) = try await c.send(.status) else { Issue.record("no status"); return }
        #expect(s.daemon.capabilities.contains("sleep-prevention"))
    }

    @Test("Sleep assertion is only toggled on change, and released on shutdown")
    func sleepIdempotent() async throws {
        let sleep = FakeSleep()
        let (svc, c) = await make(services: DaemonServices(sleep: sleep))
        _ = try await c.send(.preventSleep(seconds: 3600))
        await svc.tick(); await svc.tick()
        #expect(await sleep.systemChanges == 1)
        await svc.shutdown()
        #expect(await sleep.system == false)
    }

    @Test("Power mode: LPM policy maps to per-source energy modes and is applied once")
    func powerModes() async throws {
        let pm = FakePowerModes()
        let (_, c) = await make(services: DaemonServices(powerModes: pm))
        _ = try await c.send(.configSet(key: "power-mode.lpm", value: "battery-only"))
        let applied = await pm.applied
        #expect(applied.count == 1 && applied[0].0 == .low && applied[0].1 == .auto)
        // Setting the same value again is not re-applied.
        _ = try await c.send(.configSet(key: "power-mode.lpm", value: "battery-only"))
        #expect(await pm.applied.count == 1)
    }

    @Test("High Power Mode on a Mac without it is exit 5 and the setting is rolled back")
    func highPowerUnsupported() async throws {
        let pm = FakePowerModes(supportsHigh: false)
        let (_, c) = await make(services: DaemonServices(powerModes: pm))
        guard case .failure(let f) = try await c.send(.configSet(key: "power-mode.adapter", value: "high")) else { Issue.record("expected failure"); return }
        #expect(f.code == .unsupported)
        #expect(try await c.send(.configGet(key: "power-mode.adapter")) == .value(ConfigEntry(SettingsCatalogue.descriptor("power-mode.adapter")!, settings: Settings())))
    }

    @Test func historyRecordedOnTickAndQueried() async throws {
        let history = FakeHistory()
        let (svc, c) = await make(services: DaemonServices(history: history))
        await svc.tick(); await svc.tick()
        #expect(await history.recorded == 2)
        #expect(await history.pruned == 1)
        guard case .history(let s) = try await c.send(.history(metric: .temperature, sinceSeconds: 3600, maxPoints: 99999)) else { Issue.record("no history"); return }
        #expect(s.metric == .temperature && s.points.first?.value == 5000) // maxPoints clamped
    }

    @Test func appsUseSettingsDefaults() async throws {
        let (_, c) = await make(services: DaemonServices(energy: FakeEnergy()))
        guard case .apps(let apps) = try await c.send(.apps(threshold: nil, includeBackground: nil)) else { Issue.record("no apps"); return }
        #expect(apps.first?.name == "medium" && apps.first?.isBackground == false)
    }

    @Test func missingServicesAreExit5() async throws {
        let (_, c) = await make(services: .none)
        for req: DaemonRequest in [.history(metric: .level, sinceSeconds: 60, maxPoints: 10), .apps(threshold: nil, includeBackground: nil),
                                   .powerMode, .apiTokenList] {
            guard case .failure(let f) = try await c.send(req) else { Issue.record("expected failure for \(req)"); continue }
            #expect(f.code == .unsupported)
        }
    }

    @Test func apiTokensNeedWriteAccess() async throws {
        let tokens = FakeTokens()
        let hw = SimulatedHardware()
        let svc = DaemonService(hardware: hw, store: MemorySettingsStore(), services: DaemonServices(apiTokens: tokens))
        let user = InProcessClient(service: svc, caller: CallerInfo(uid: 502, userName: "guest", isAdmin: false))
        guard case .failure(let f) = try await user.send(.apiTokenList) else { Issue.record("expected denial"); return }
        #expect(f.code == .permissionDenied)
        let c = InProcessClient(service: svc, caller: admin)
        #expect(try await c.send(.apiTokenCreate(name: "ha", readOnly: true)) == .apiTokenCreated(name: "ha", token: "vct_secret"))
        guard case .apiTokens(let list) = try await c.send(.apiTokenList) else { Issue.record("no list"); return }
        #expect(list.map(\.name) == ["ha"])
        // The secret never appears in the event log.
        guard case .events(let events) = try await c.send(.events(limit: 50)) else { return }
        #expect(!events.contains { $0.detail.contains("vct_secret") })
    }

    @Test func diagnosticsListServices() async throws {
        let (_, c) = await make(services: DaemonServices(history: FakeHistory(), sleep: FakeSleep()))
        guard case .diagnostics(let d) = try await c.send(.diagnostics) else { Issue.record("no diagnostics"); return }
        #expect(d["services"] == "history,sleep")
        #expect(d["backend"] == "simulated")
    }
}

@Suite("Uninstall reset (PID §8.4)")
struct ResetHardwareTests {
    @Test func resetRestoresAndSuspendsControl() async throws {
        let hw = SimulatedHardware()
        await hw.set(percent: 70)
        let sleep = FakeSleep()
        let svc = DaemonService(hardware: hw, store: MemorySettingsStore(), services: DaemonServices(sleep: sleep))
        let c = InProcessClient(service: svc, caller: CallerInfo(uid: 0, isAdmin: true))
        _ = try await c.send(.preventSleep(seconds: nil))
        let appliedBefore = await hw.applied.count
        guard case .ok = try await c.send(.resetHardware) else { Issue.record("reset failed"); return }
        #expect(await hw.restoreCount >= 1)
        #expect(await sleep.system == false)
        _ = try await c.send(.setLimit(60))
        await svc.tick()
        #expect(await hw.applied.count == appliedBefore) // nothing applied after the reset
        guard case .status = try await c.send(.status) else { Issue.record("status must still work"); return }
    }

    @Test func standardUserCannotReset() async throws {
        let svc = DaemonService(hardware: SimulatedHardware(), store: MemorySettingsStore())
        let c = InProcessClient(service: svc, caller: CallerInfo(uid: 502, isAdmin: false))
        guard case .failure(let f) = try await c.send(.resetHardware) else { Issue.record("expected denial"); return }
        #expect(f.code == .permissionDenied)
    }
}

@Suite("HTTP API callers (R11)")
struct RemoteCallerTests {
    let token = CallerInfo(uid: .max, userName: "token:homeassistant", isAdmin: true, sshClient: "http:192.0.2.10")

    @Test("Tokens cannot touch security.* / api.*, tokens or the hardware reset", arguments: [
        DaemonRequest.configSet(key: "security.allowed-users", value: "x"), .configSet(key: "api.bind", value: "0.0.0.0"),
        .configReset(key: nil), .configReset(key: "api.port"), .configImport(settings: ["security.require-sudo": .bool(false)], dryRun: false),
        .apiTokenCreate(name: "more", readOnly: false), .apiTokenRevoke(name: "x"), .resetHardware,
    ])
    func restricted(request: DaemonRequest) {
        #expect(Authorizer.check(request, caller: token, settings: Settings())?.code == .permissionDenied)
    }

    @Test func ordinaryWritesAllowedAndLoggedWithTokenName() async throws {
        #expect(Authorizer.check(.configSet(key: "limit", value: "80"), caller: token, settings: Settings()) == nil)
        let svc = DaemonService(hardware: SimulatedHardware(), store: MemorySettingsStore())
        _ = await svc.handle(.setLimit(75), caller: token)
        guard case .events(let events) = await svc.handle(.events(limit: 10), caller: CallerInfo(uid: 0, isAdmin: true)) else { return }
        let cmd = events.first { $0.kind == "command" }
        #expect(cmd?.userName == "token:homeassistant" && cmd?.sshClient == "http:192.0.2.10")
    }
}

@Suite("Native-only backend (this Mac's configuration)")
struct NativeOnlyTests {
    @Test("Discharge on a native-only backend lowers the target but never claims the adapter is off")
    func dischargeNativeOnly() async throws {
        let hw = SimulatedHardware(limitCapability: .nativeSteps([80, 85, 90, 95, 100]), enforces: [.targetLimit])
        await hw.set(percent: 90)
        let svc = DaemonService(hardware: hw, store: MemorySettingsStore(), clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        let c = InProcessClient(service: svc, caller: CallerInfo(uid: 0, isAdmin: true))
        #expect(try await c.send(.discharge(to: 80)) == .ok(message: "discharging to 80%"))
        guard case .status(let s) = try await c.send(.status) else { Issue.record("no status"); return }
        #expect(s.adapter.enabled)
        #expect(s.targetLimit == 80)
        #expect(s.limitSteps == [80, 85, 90, 95, 100])
    }
}

@Suite("External limit changes (R13)")
struct LimitOverrideTests {
    @Test func externalChangeIsLogged() async throws {
        let hw = SimulatedHardware(limitCapability: .nativeSteps([80, 85, 90, 95, 100]), enforces: [.targetLimit])
        await hw.set(percent: 70)
        await hw.set(hardwareLimit: 80)
        let svc = DaemonService(hardware: hw, store: MemorySettingsStore(Settings()))
        await svc.tick()
        await svc.tick()
        await hw.set(hardwareLimit: 95) // e.g. changed in System Settings or by another app
        await svc.tick()
        guard case .events(let events) = await svc.handle(.events(limit: 50), caller: CallerInfo(uid: 0, isAdmin: true)) else { return }
        #expect(events.filter { $0.kind == "limitOverridden" }.count == 1)
    }
}

@Suite("Reported state")
struct ReportedStateTests {
    @Test func nativeDrainIsReportedAsDischarging() {
        #expect(DaemonService.reportedState(decided: .pause, observed: .discharging) == .discharging)
        #expect(DaemonService.reportedState(decided: .pause, observed: .pause) == .pause)
        #expect(DaemonService.reportedState(decided: .sailing, observed: .discharging) == .sailing)
        #expect(DaemonService.reportedState(decided: nil, observed: .charging) == .charging)
        // With an adapter switch the decision is authoritative (telemetry lags one tick).
        #expect(DaemonService.reportedState(decided: .pause, observed: .discharging, backendControlsAdapter: true) == .pause)
    }
}
