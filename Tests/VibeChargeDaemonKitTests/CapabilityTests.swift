import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeDaemonKit

private let admin = CallerInfo(uid: 501, userName: "alice", isAdmin: true, sshClient: "192.0.2.10")
private let standard = CallerInfo(uid: 502, userName: "bob", isAdmin: false)

private func code(_ r: DaemonResponse) -> VChargeExitCode? {
    if case .failure(let f) = r { return f.code }
    return nil
}

private func service(enforces: ControlCapability, capability: Settings.LimitCapability = .continuous,
                     percent: Int = 90, store: MemorySettingsStore = MemorySettingsStore()) async -> (DaemonService, SimulatedHardware) {
    let hw = SimulatedHardware(limitCapability: capability, enforces: enforces)
    await hw.set(percent: percent)
    return (DaemonService(hardware: hw, store: store), hw)
}

@Suite("Backend capabilities (PID §8.5)")
struct CapabilityTests {
    @Test("Read-only backend rejects every control command with exit 5")
    func readOnlyRejects() async throws {
        let (svc, _) = await service(enforces: [])
        let c = InProcessClient(service: svc, caller: admin)
        for req: DaemonRequest in [.setLimit(70), .configSet(key: "limit", value: "70"), .pause, .discharge(to: 50),
                                   .topUp(start: true), .calibrate(start: true), .preventSleep(seconds: 60),
                                   .configSet(key: "heat.enabled", value: "on")] {
            #expect(code(try await c.send(req)) == .unsupported, "\(req)")
        }
        // Non-hardware settings and turning features off remain possible.
        #expect(code(try await c.send(.configSet(key: "security.require-sudo", value: "off"))) == nil)
        #expect(code(try await c.send(.configSet(key: "heat.enabled", value: "off"))) == nil)
        #expect(code(try await c.send(.configSet(key: "limit", value: "80"))) == nil, "unchanged value is a no-op")
    }

    @Test("Read-only status reports observed state and enforced=false")
    func readOnlyStatus() async throws {
        let (svc, hw) = await service(enforces: [], percent: 100)
        await hw.set(hardwareLimit: 85)
        guard case .status(let s) = try await InProcessClient(service: svc, caller: standard).send(.status) else { Issue.record("status"); return }
        #expect(!s.enforced)
        #expect(s.state == .charging, "observed from telemetry (simulated battery reports charging), not the policy's 'pause'")
        #expect(s.hardwareLimit == 85)
        #expect(s.warnings.contains { $0.contains("not in effect") })
        #expect(s.warnings.contains { $0.contains("85%") })
    }

    @Test("Native-limit-like backend: only target-limit features are accepted")
    func nativeLike() async throws {
        let (svc, _) = await service(enforces: [.targetLimit], capability: .nativeSteps([80, 85, 90, 95, 100]))
        let c = InProcessClient(service: svc, caller: admin)
        #expect(code(try await c.send(.setLimit(85))) == nil)
        #expect(code(try await c.send(.topUp(start: true))) == nil)
        #expect(code(try await c.send(.topUp(start: false))) == nil)
        #expect(code(try await c.send(.discharge(to: 80))) == nil, "native drain")
        #expect(code(try await c.send(.configSet(key: "heat.enabled", value: "on"))) == .unsupported)
        #expect(code(try await c.send(.configSet(key: "sailing.enabled", value: "on"))) == .unsupported)
        #expect(code(try await c.send(.configSet(key: "sleep.stop-charging", value: "on"))) == .unsupported)
        #expect(code(try await c.send(.preventSleep(seconds: nil))) == .unsupported)
        #expect(code(try await c.send(.calibrate(start: true))) == .unsupported)
        #expect(code(try await c.send(.configSet(key: "led.mode", value: "always-off"))) == .unsupported)
        if case .failure(let f) = try await c.send(.configSet(key: "heat.enabled", value: "on")) {
            #expect(f.message.contains("needs charge-inhibit"))
        }
    }

    @Test("Import is checked key by key")
    func importChecked() async throws {
        let (svc, _) = await service(enforces: [.targetLimit])
        let c = InProcessClient(service: svc, caller: admin)
        #expect(code(try await c.send(.configImport(settings: ["sailing.enabled": .bool(true)], dryRun: false))) == .unsupported)
        #expect(code(try await c.send(.configImport(settings: ["limit": .int(85), "sailing.enabled": .bool(false)], dryRun: false))) == nil)
    }

    @Test("Power-mode control without the service is unsupported (exit 5)")
    func powerModeWithoutService() async throws {
        let (svc, _) = await service(enforces: .all)
        if case .failure(let f) = try await InProcessClient(service: svc, caller: admin).send(.configSet(key: "power-mode.lpm", value: "always-on")) {
            #expect(f.code == .unsupported && f.message.contains("not available"))
        } else { Issue.record("expected failure") }
    }
}

@Suite("Daemon safety")
struct DaemonSafetyTests {
    @Test("First run adopts the limit already set on the Mac")
    func adoptsExistingLimit() async throws {
        let store = MemorySettingsStore(nil)
        let (svc, hw) = await service(enforces: [.targetLimit], capability: .nativeSteps([80, 85, 90, 95, 100]), store: store)
        await hw.set(hardwareLimit: 85)
        await svc.tick()
        #expect(store.load().limit == 85)
    }

    @Test("Existing settings are never overwritten by adoption")
    func noAdoptionWithSettings() async {
        var s = Settings(); s.limit = 90
        let store = MemorySettingsStore(s)
        let (svc, hw) = await service(enforces: [.targetLimit], store: store)
        await hw.set(hardwareLimit: 85)
        await svc.tick()
        #expect(store.load().limit == 90)
    }

    @Test("Telemetry failure triggers the fail-safe")
    func telemetryFailureRestores() async {
        let (svc, hw) = await service(enforces: .all)
        await hw.set(failReads: true)
        let d = await svc.tick()
        #expect(d == nil)
        #expect(await hw.restoreCount == 1)
    }

    @Test("Audit log hides uids and SSH addresses from non-admin callers")
    func eventPrivacy() async throws {
        let (svc, _) = await service(enforces: .all)
        _ = try await InProcessClient(service: svc, caller: admin).send(.setLimit(70))
        guard case .events(let mine) = try await InProcessClient(service: svc, caller: admin).send(.events(limit: 5)),
              case .events(let theirs) = try await InProcessClient(service: svc, caller: standard).send(.events(limit: 5))
        else { Issue.record("events"); return }
        #expect(mine.contains { $0.sshClient == "192.0.2.10" })
        #expect(!theirs.contains { $0.sshClient != nil || $0.uid != nil })
    }
}
