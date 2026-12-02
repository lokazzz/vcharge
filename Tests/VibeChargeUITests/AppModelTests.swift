import Foundation
import Testing
import VibeChargeCore
import VibeChargeDaemonKit
@testable import VibeChargeUI

@Suite("AppModel")
@MainActor
struct AppModelTests {
    @Test func refreshLoadsStatusAndConfig() async {
        let client = FakeDaemonClient()
        let model = Fixtures.model(client: client)
        await model.refresh()
        #expect(model.connection == .connected)
        #expect(model.status?.battery.percent == 72)
        #expect(model.status?.state == .charging)
        #expect(model.config["limit"]?.value == .int(80))
        #expect(client.requests.prefix(2) == [.status, .configList])
        #expect(model.banner == nil)
        #expect(!model.isReadOnly)
    }

    @Test func statusUpdatesReplacePreviousSnapshot() async {
        let client = FakeDaemonClient()
        let model = Fixtures.model(client: client)
        await model.refresh()
        client.setHandler(FakeDaemonClient.standard(status: Fixtures.status(state: .pause, percent: 80)))
        await model.refreshStatus()
        #expect(model.status?.state == .pause)
        #expect(model.status?.battery.percent == 80)
    }

    @Test func unreachableDaemonShowsDoctorBanner() async {
        let model = Fixtures.model(client: ThrowingClient())
        await model.refresh()
        guard case .unreachable(let message) = model.connection else { Issue.record("expected unreachable"); return }
        #expect(message.contains("vcharge doctor"))
        #expect(model.status == nil)
        #expect(model.menuBarLabel.symbolName == MenuBarLabelModel.unreachableSymbol)
        #expect(model.menuBarLabel.percentageText == "--")
    }

    @Test func unreachableResponseCodeIsTreatedAsUnreachable() async {
        let client = FakeDaemonClient { _ in .failure(DaemonFailure(.daemonUnreachable, "down")) }
        let model = Fixtures.model(client: client)
        await model.refresh()
        #expect(model.connection != .connected)
    }

    @Test func reconnectsAfterDaemonComesBack() async {
        let client = FakeDaemonClient { _ in throw DaemonFailure(.daemonUnreachable, "down") }
        let model = Fixtures.model(client: client)
        await model.refresh()
        #expect(!model.connection.isConnected)
        client.setHandler(FakeDaemonClient.standard())
        await model.refresh()
        #expect(model.connection == .connected)
    }

    @Test func unsupportedActionShowsNotAvailableBanner() async {
        let client = FakeDaemonClient { r in
            if r.isWrite { return .failure(DaemonFailure(.unsupported, "discharging is not supported by the read-only backend on this Mac")) }
            return try FakeDaemonClient.standard()(r)
        }
        let model = Fixtures.model(client: client)
        await model.refresh()
        await model.discharge()
        #expect(model.banner?.kind == .notAvailable)
        #expect(model.banner?.title == "Not available on this Mac")
        #expect(model.banner?.message.contains("read-only backend") == true)
        #expect(model.connection == .connected)
    }

    @Test func otherFailuresMapToBanners() async {
        let codes: [(VChargeExitCode, Banner.Kind)] = [(.permissionDenied, .permission), (.preconditionFailed, .precondition),
                                                       (.locked, .locked), (.usage, .error), (.failure, .error)]
        for (code, kind) in codes {
            let client = FakeDaemonClient { r in r.isWrite ? .failure(DaemonFailure(code, "msg")) : try FakeDaemonClient.standard()(r) }
            let model = Fixtures.model(client: client)
            await model.setLimit(70)
            #expect(model.banner?.kind == kind, "code \(code)")
        }
    }

    @Test func unsupportedDataIsPerFeatureNotGlobal() async {
        let client = FakeDaemonClient()
        let model = Fixtures.model(client: client)
        model.settings.applyPreset(.powerUser) // graphs, apps, power mode
        await model.refresh()
        #expect(model.banner == nil)
        if case .unavailable(let m) = model.availability(of: .history) { #expect(m.contains("not implemented")) } else { Issue.record("history") }
        if case .unavailable = model.availability(of: .apps) {} else { Issue.record("apps") }
        if case .unavailable = model.availability(of: .powerMode) {} else { Issue.record("powerMode") }
        // Not retried on every poll.
        client.reset()
        await model.refresh()
        #expect(!client.requests.contains { if case .apps = $0 { true } else { false } })
    }

    @Test func dataFetchedOnlyWhenNeeded() async {
        let client = FakeDaemonClient()
        let model = Fixtures.model(client: client)
        model.settings.applyPreset(.minimalist)
        await model.refresh()
        #expect(client.requests == [.status, .configList])
        model.settings.applyPreset(.healthFocused)
        #expect(Set(model.neededMetrics()) == [.capacity, .cycles, .temperature])
        #expect(model.neededFeatures() == [.history])
    }

    @Test func historyIsStoredPerMetric() async {
        let points = [HistoryPoint(date: Fixtures.now, value: 70), HistoryPoint(date: Fixtures.now, value: 71)]
        let client = FakeDaemonClient { r in
            if case .history(let m, _, _) = r { return .history(HistorySeries(metric: m, points: points)) }
            return try FakeDaemonClient.standard()(r)
        }
        let model = Fixtures.model(client: client)
        model.settings.popoverLayout = [PopoverWidget(.batteryLevelGraph)]
        await model.refresh()
        #expect(model.history[.level]?.points.count == 2)
        #expect(model.availability(of: .history) == .available)
        #expect(client.requests.contains(.history(metric: .level, sinceSeconds: 24 * 3600, maxPoints: 120)))
    }

    @Test func readOnlyBackendIsIndicated() async {
        let client = FakeDaemonClient(FakeDaemonClient.standard(status: Fixtures.status(state: .charging, enforced: false, backend: "read-only")))
        let model = Fixtures.model(client: client)
        await model.refresh()
        #expect(model.isReadOnly)
        #expect(model.menuBarLabel.accessibilityLabel.contains("read-only"))
    }

    @Test func actionsSendTheRightRequests() async {
        let client = FakeDaemonClient()
        let model = Fixtures.model(client: client)
        await model.refresh()
        client.reset()
        await model.setLimit(75)
        await model.discharge(to: 60)
        await model.discharge()
        await model.stopDischarge()
        await model.topUp(start: true)
        await model.topUp(start: false)
        await model.calibrate(start: true)
        await model.calibrate(start: false)
        await model.preventSleep(seconds: 1800)
        await model.preventSleep(seconds: nil)
        await model.allowSleep()
        await model.setConfig("heat.enabled", "on")
        await model.pauseCharging()
        await model.resumeCharging()
        await model.setLowPowerMode(true)
        let task = ScheduleTask(id: "t1", action: .calibrate, start: Fixtures.now, recurrence: .monthly)
        await model.addSchedule(task)
        await model.setScheduleActive(id: "t1", active: false)
        await model.removeSchedule(id: "t1")
        #expect(client.writeRequests == [
            .setLimit(75), .discharge(to: 60), .discharge(to: nil), .stopDischarge, .topUp(start: true), .topUp(start: false),
            .calibrate(start: true), .calibrate(start: false), .preventSleep(seconds: 1800), .preventSleep(seconds: nil),
            .allowSleep, .configSet(key: "heat.enabled", value: "on"), .pause, .resume,
            .configSet(key: "power-mode.lpm", value: "always-on"),
            .scheduleAdd(task), .scheduleSetActive(id: "t1", active: false), .scheduleRemove(id: "t1"),
        ])
        // Every write is followed by a status refresh.
        #expect(client.requests.filter { $0 == .status }.count >= 18)
    }

    @Test func toggleChargingPausesWhileChargingAndResumesOtherwise() async {
        let client = FakeDaemonClient()
        let model = Fixtures.model(client: client)
        await model.refresh()
        client.reset()
        await model.toggleCharging()
        #expect(client.writeRequests == [.pause])
        client.setHandler(FakeDaemonClient.standard(status: Fixtures.status(state: .pause)))
        await model.refreshStatus()
        client.reset()
        await model.toggleCharging()
        #expect(client.writeRequests == [.resume])
    }

    @Test func toggleLowPowerModeUsesCurrentState() async {
        let client = FakeDaemonClient()
        let model = Fixtures.model(client: client, lowPower: true)
        await model.refresh()
        #expect(model.lowPowerMode)
        client.reset()
        await model.toggleLowPowerMode()
        #expect(client.writeRequests == [.configSet(key: "power-mode.lpm", value: "always-off")])
    }

    @Test func notificationsPostedOnTransitions() async {
        let notifier = RecordingNotifier()
        let client = FakeDaemonClient(FakeDaemonClient.standard(status: Fixtures.status(state: .discharging, percent: 81)))
        let model = Fixtures.model(client: client, notifier: notifier)
        await model.refreshStatus()
        #expect(notifier.posted.isEmpty)
        client.setHandler(FakeDaemonClient.standard(status: Fixtures.status(state: .macosCalibration, percent: 80, macOSCalibration: true, heatTripped: true)))
        await model.refreshStatus()
        let kinds = notifier.posted.map(\.kind)
        #expect(kinds.contains(.macOSCalibrationStarted))
        #expect(kinds.contains(.dischargeFinished))
        #expect(kinds.contains(.heatProtectionTripped))
        #expect(notifier.posted.first { $0.kind == .macOSCalibrationStarted }?.title == "macOS is forcing a battery calibration")
    }

    @Test func systemNotifierIsInertOutsideAnAppBundle() {
        #expect(!SystemNotifier.isAvailable)
        let n = SystemNotifier()
        n.requestAuthorization()
        n.post(StatusEventDetector.macOSCalibrationNotice) // must not raise
    }

    @Test func quitOnlyOwnApps() async {
        let terminator = FakeTerminator()
        let model = Fixtures.model(client: FakeDaemonClient(), terminator: terminator)
        model.quit(EnergyApp(pid: 90_001, name: "Editor", bundleID: nil, energyImpact: 50, isBackground: false))
        #expect(terminator.quit == [90_001])
        #expect(model.banner == nil)
        model.quit(EnergyApp(pid: 1, name: "launchd", bundleID: nil, energyImpact: 50, isBackground: true))
        #expect(terminator.quit == [90_001])
        #expect(model.banner?.title.contains("Can't quit") == true)
    }

    @Test func workspaceTerminatorRefusesSelfAndSystemProcesses() {
        let t = WorkspaceAppTerminator()
        #expect(!t.canQuit(pid: ProcessInfo.processInfo.processIdentifier))
        #expect(!t.canQuit(pid: 1))
    }

    @Test func calibrationWidgetAppearsWhileCalibrating() async {
        let client = FakeDaemonClient(FakeDaemonClient.standard(status: Fixtures.status(state: .calibration, calibration: .dischargeTo10)))
        let model = Fixtures.model(client: client)
        await model.refreshStatus()
        #expect(model.popoverWidgets.first?.kind == .calibration)
        #expect(!model.settings.popoverLayout.contains { $0.kind == .calibration })
    }

    @Test func endToEndWithSimulatedDaemon() async {
        let sim = SimulatedDaemon(caller: Fixtures.caller)
        let model = Fixtures.model(client: sim)
        model.settings.applyPreset(.powerUser)
        await model.refresh()
        #expect(model.status?.daemon.backend == "simulated")
        #expect(model.availability(of: .history) == .available)
        #expect(!model.apps.isEmpty)
        await model.setLimit(70)
        #expect(model.status?.limit == 70)
        #expect(model.banner == nil)
        await model.setLimit(10)   // out of range → usage error banner, no crash
        #expect(model.banner?.kind == .error)
    }

    @Test func clientSelectionMatchesCLI() {
        #expect(DaemonConnection.mode(environment: ["VCHARGE_SIMULATED": "1"]) == .simulated)
        #expect(DaemonConnection.mode(environment: ["VCHARGE_XPC_USER": "1"]) == .userAgent)
        #expect(DaemonConnection.mode(environment: [:]) == .privileged)
        #expect(DaemonConnection.mode(environment: ["VCHARGE_SIMULATED": "1", "VCHARGE_XPC_USER": "1"]) == .simulated)
    }
}

@Suite("StatusEventDetector")
struct StatusEventDetectorTests {
    @Test func firstSnapshotOnlyAnnouncesRunningMacOSCalibration() {
        #expect(StatusEventDetector.notices(previous: nil, current: Fixtures.status()).isEmpty)
        #expect(StatusEventDetector.notices(previous: nil, current: Fixtures.status(macOSCalibration: true)).map(\.kind) == [.macOSCalibrationStarted])
    }

    @Test func calibrationAndTopUpEndings() {
        let n1 = StatusEventDetector.notices(previous: Fixtures.status(state: .calibration, calibration: .chargeToFullAgain),
                                             current: Fixtures.status(state: .pause))
        #expect(n1.map(\.kind) == [.calibrationFinished])
        let n2 = StatusEventDetector.notices(previous: Fixtures.status(state: .topup), current: Fixtures.status(state: .unplugged))
        #expect(n2.map(\.kind) == [.topUpEnded])
        let n3 = StatusEventDetector.notices(previous: Fixtures.status(macOSCalibration: true), current: Fixtures.status())
        #expect(n3.map(\.kind) == [.macOSCalibrationEnded])
    }
}
