import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeUI

@Suite("Shortcuts / App Intents", .serialized)
struct IntentTests {
    @Test func everyF09ActionMapsToTheRightRequests() {
        let cases: [(ShortcutAction, [DaemonRequest])] = [
            (.enableHighPowerMode(.both), [.configSet(key: "power-mode.battery", value: "high"), .configSet(key: "power-mode.adapter", value: "high")]),
            (.enableHighPowerMode(.adapter), [.configSet(key: "power-mode.adapter", value: "high")]),
            (.disableHighPowerMode(.battery), [.configSet(key: "power-mode.battery", value: "auto")]),
            (.enableLowPowerMode, [.configSet(key: "power-mode.lpm", value: "always-on")]),
            (.disableLowPowerMode, [.configSet(key: "power-mode.lpm", value: "always-off")]),
            (.getBatteryPercentage, [.status]),
            (.getChargeLimit, [.status]),
            (.getState, [.status]),
            (.getTemperature, [.status]),
            (.pauseCharging, [.pause]),
            (.setChargeLimit(75), [.setLimit(75)]),
            (.startDischarge(to: nil), [.discharge(to: nil)]),
            (.startDischarge(to: 60), [.discharge(to: 60)]),
            (.topUp, [.topUp(start: true)]),
            (.setMagSafeLED(.green), [.setLED(.green)]),
            (.startCalibration, [.calibrate(start: true)]),
        ]
        for (action, requests) in cases { #expect(action.requests == requests, "\(action)") }
    }

    @Test func intentsExposeTheirActions() {
        #expect(EnableHighPowerModeIntent().action == .enableHighPowerMode(.both))
        #expect(DisableHighPowerModeIntent().action == .disableHighPowerMode(.both))
        #expect(EnableLowPowerModeIntent().action == .enableLowPowerMode)
        #expect(DisableLowPowerModeIntent().action == .disableLowPowerMode)
        #expect(GetBatteryPercentageIntent().action == .getBatteryPercentage)
        #expect(GetChargeLimitIntent().action == .getChargeLimit)
        #expect(GetStateIntent().action == .getState)
        #expect(GetTemperatureIntent().action == .getTemperature)
        #expect(PauseChargingIntent().action == .pauseCharging)
        #expect(SetChargeLimitIntent(limit: 70).action == .setChargeLimit(70))
        #expect(StartDischargeIntent().action == .startDischarge(to: nil))
        #expect(TopUpIntent().action == .topUp)
        #expect(SetMagSafeLEDIntent().action == .setMagSafeLED(.green))
        #expect(StartCalibrationIntent().action == .startCalibration)
    }

    @Test func getStateUsesTheShortcutsEnum() {
        #expect(ShortcutsState.allCases.map(\.rawValue) == ["charging", "pause", "sailing", "discharging", "topup", "heatProtect", "calibration", "exit"])
        let expected: [ChargeState: ShortcutsState] = [
            .charging: .charging, .pause: .pause, .sailing: .sailing, .discharging: .discharging, .topup: .topup,
            .heatProtect: .heatProtect, .calibration: .calibration, .macosCalibration: .calibration, .unplugged: .pause, .exit: .exit]
        for state in ChargeState.allCases { #expect(ShortcutsState(state) == expected[state], "\(state)") }
        for s in ShortcutsState.allCases { #expect(ChargeStateAppEnum(s).rawValue == s.rawValue) }
    }

    @Test func bridgeReturnsValues() async throws {
        let client = FakeDaemonClient(FakeDaemonClient.standard(status: Fixtures.status(state: .unplugged, percent: 64, limit: 85)))
        let bridge = ShortcutsBridge(client: client)
        #expect(try await bridge.run(.getBatteryPercentage) == .integer(64))
        #expect(try await bridge.run(.getChargeLimit) == .integer(85))
        #expect(try await bridge.run(.getState) == .state(.pause))
        #expect(try await bridge.run(.getTemperature) == .temperature(31.4))
        #expect(try await bridge.run(.pauseCharging) == .done("ok"))
        #expect(try await bridge.run(.enableHighPowerMode(.both)) == .done("power-mode.adapter = high"))
        #expect(client.requests.suffix(3) == [.pause, .configSet(key: "power-mode.battery", value: "high"), .configSet(key: "power-mode.adapter", value: "high")])
    }

    @Test func bridgeReportsUnsupportedAsNotAvailable() async {
        let client = FakeDaemonClient { _ in .failure(DaemonFailure(.unsupported, "power mode control is not implemented yet")) }
        let bridge = ShortcutsBridge(client: client)
        await #expect(throws: ShortcutError(.unsupported, "Not available on this Mac: power mode control is not implemented yet")) {
            try await bridge.run(.enableLowPowerMode)
        }
        // LED colours go to the daemon, which decides whether this Mac supports them.
        client.reset()
        _ = try? await bridge.run(.setMagSafeLED(.orange))
        #expect(client.requests == [.setLED(.orange)])
    }

    @Test func bridgeReportsUnreachable() async {
        let bridge = ShortcutsBridge(client: ThrowingClient())
        do {
            _ = try await bridge.run(.getState)
            Issue.record("expected failure")
        } catch let e as ShortcutError {
            #expect(e.code == .daemonUnreachable)
            #expect(e.message.contains("vcharge doctor"))
        } catch { Issue.record("\(error)") }
    }

    @Test func intentsPerformThroughInjectedClient() async throws {
        let client = FakeDaemonClient()
        ShortcutsEnvironment.setClientFactory { client }
        defer { ShortcutsEnvironment.setClientFactory { DaemonConnection.makeClient() } }
        _ = try await SetChargeLimitIntent(limit: 77).perform()
        _ = try await TopUpIntent().perform()
        #expect(client.writeRequests == [.setLimit(77), .topUp(start: true)])
    }

    @Test func appShortcutsUseOnlyKnownIntents() {
        #expect(VibeChargeShortcuts.appShortcuts.count == 10) // App Shortcuts limit
    }
}
