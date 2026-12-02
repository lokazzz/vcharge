import Foundation
import VibeChargeCore
import VibeChargeSchedule

/// The daemon's single source of truth (PID §7.1). GUI, CLI, Shortcuts and the HTTP API all call `handle`.
public actor DaemonService {
    private let hardware: any ChargeHardware
    private let store: any SettingsStore
    private let services: DaemonServices
    private let clock: @Sendable () -> Date
    private let startDate: Date

    private var settings: Settings
    private var engine = PolicyEngine()
    private var lastTelemetry: BatteryTelemetry?
    private var lastDecision: PolicyDecision?
    private var lastMacOSCalibration = false
    private var limitBeforePause: Int?
    private var lastHardwareLimit: Int?
    /// First run (no saved settings): adopt the limit already in force on the Mac instead of overwriting it.
    private var needsLimitAdoption: Bool
    private var events: [EventRecord] = []
    private static let maxEvents = 500
    private var lastPrune: Date?
    private var runningSchedules = false
    /// Set by `resetHardware` (uninstall): keep reporting status but never touch the hardware again.
    private var controlSuspended = false
    /// Limit read back right after our last successful apply; a different value later means someone else changed it (R13).
    private var expectedHardwareLimit: Int?
    private var scheduledWake: Date?
    private var wakeSyncedOnce = false
    /// Identity used in the audit log for actions started by the scheduler.
    private static let schedulerCaller = CallerInfo(uid: 0, userName: "schedule", isAdmin: true)
    private static let wakeID = "next-scheduled-task"
    /// Wake slightly before the task so the daemon is running when it is due.
    private static let wakeLead: TimeInterval = 60
    private var sleepAssertionHeld: (system: Bool, display: Bool) = (false, false)

    public init(hardware: any ChargeHardware, store: any SettingsStore, services: DaemonServices = .none,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.hardware = hardware
        self.store = store
        self.services = services
        self.clock = clock
        self.startDate = clock()
        let loaded = store.loadIfPresent()
        self.settings = loaded ?? Settings()
        self.needsLimitAdoption = (loaded == nil)
    }

    // MARK: Control loop

    /// One evaluation cycle: read → decide → enforce. Called every few seconds and after every event or command.
    @discardableResult
    public func tick(sleepImminent: Bool = false) async -> PolicyDecision? {
        if !sleepImminent { await runDueSchedules() }
        do {
            let telemetry = try await hardware.readTelemetry()
            let macOSCalibration = await hardware.isMacOSCalibrationActive()
            lastHardwareLimit = await hardware.hardwareLimit()
            if needsLimitAdoption {
                needsLimitAdoption = false
                if let hl = lastHardwareLimit, (20...100).contains(hl), hl != settings.limit {
                    var s = settings
                    s.limit = hl
                    try? commit(s)
                    log("adoptedLimit", detail: "first run: using the limit already set on this Mac (\(hl)%)")
                }
            }
            lastTelemetry = telemetry
            lastMacOSCalibration = macOSCalibration
            await recordHistory(telemetry)
            let decision = engine.evaluate(PolicyInput(settings: settings, battery: telemetry, now: clock(),
                                                       macOSCalibrationActive: macOSCalibration, sleepImminent: sleepImminent))
            for e in decision.events { log(e.rawValue, detail: "state=\(decision.state.rawValue)") }
            if hardware.canControl && !controlSuspended {
                if let expected = expectedHardwareLimit, let hl = lastHardwareLimit, hl != expected, !macOSCalibration {
                    log("limitOverridden", detail: "the limit on this Mac was changed outside VibeCharge (\(expected)% → \(hl)%); re-applying")
                }
                do {
                    try await hardware.apply(decision)
                    expectedHardwareLimit = await hardware.hardwareLimit()
                }
                catch {
                    log("applyFailed", detail: "\(error)")
                    try? await hardware.restoreDefaults()
                }
            }
            await applySleep(decision)
            lastDecision = decision
            return decision
        } catch {
            // Fail-safe (PID §8): if we cannot see the battery, we must not keep it inhibited or disconnected.
            log("telemetryFailed", detail: "\(error)")
            if hardware.canControl {
                try? await hardware.restoreDefaults()
                log("failSafeTriggered", detail: "telemetry unavailable; charging and adapter restored")
            }
            lastDecision = nil
            return nil
        }
    }

    /// Current settings (for the hosting process, e.g. to start or stop the HTTP API).
    public func currentSettings() -> Settings { settings }

    /// Fail-safe on exit (PID §8.1): always re-enable charging and the adapter.
    public func shutdown() async {
        log("shutdown", detail: "restoring charging and adapter")
        try? await hardware.restoreDefaults()
        await services.sleep?.setPreventSystemSleep(false, reason: "VibeCharge exiting")
        await services.sleep?.setPreventDisplaySleep(false, reason: "VibeCharge exiting")
    }

    /// Hardware capabilities plus OS-level ones provided by services (sleep prevention needs no hardware).
    private var enforces: ControlCapability {
        var e = hardware.enforces
        if services.sleep != nil { e.insert(.sleepPrevention) }
        return e
    }

    private func recordHistory(_ telemetry: BatteryTelemetry) async {
        guard let history = services.history else { return }
        let now = clock()
        await history.record(telemetry, at: now)
        if lastPrune.map({ now.timeIntervalSince($0) > 3600 }) ?? true {
            lastPrune = now
            await history.prune(now: now)
        }
    }

    /// Holds or releases the sleep assertions to match the decision (F11, sleep control). Only on change.
    private func applySleep(_ decision: PolicyDecision) async {
        guard let sleep = services.sleep, !controlSuspended else { return }
        let system = decision.preventSleep
        let display = system && settings.sleepUntilLimitDisplaySleep == .never
        if system != sleepAssertionHeld.system {
            await sleep.setPreventSystemSleep(system, reason: "VibeCharge: sleep control")
            log(system ? "sleepPrevented" : "sleepAllowed", detail: "system sleep assertion \(system ? "held" : "released")")
        }
        if display != sleepAssertionHeld.display {
            await sleep.setPreventDisplaySleep(display, reason: "VibeCharge: keep display awake")
        }
        sleepAssertionHeld = (system, display)
    }

    private func applyPowerModes() async throws {
        guard let pm = services.powerModes else {
            throw DaemonFailure(.unsupported, "power mode control is not available in this daemon")
        }
        let modes = settings.effectiveEnergyModes
        let state = await pm.read()
        if !state.supportsHighPower, modes.battery == .high || modes.adapter == .high {
            throw DaemonFailure(.unsupported, "High Power Mode is not supported on this Mac")
        }
        try await pm.apply(battery: modes.battery, adapter: modes.adapter)
    }

    // MARK: Scheduler (F08)

    /// Runs tasks that are due. Missed tasks run once if `schedule.catch-up` is on, otherwise they are skipped.
    private func runDueSchedules() async {
        guard let engine = services.schedule, !runningSchedules else { return }
        runningSchedules = true
        defer { runningSchedules = false }
        let now = clock()
        let due = engine.due(now: now, catchUp: settings.scheduleCatchUp)
        for d in due {
            let outcome = await execute(d.task.action)
            engine.recordRun(ScheduleRun(taskID: d.task.id, action: d.task.action, scheduledFor: d.scheduledFor,
                                         ranAt: clock(), outcome: outcome, caughtUp: d.caughtUp))
            log("scheduleRun", detail: "\(d.task.action.cliName) id=\(d.task.id.prefix(8))\(d.caughtUp ? " (caught up)" : ""): \(outcome)")
        }
        if let e = engine.lastSaveError { log("scheduleSaveFailed", detail: e.description) }
        if !due.isEmpty || !wakeSyncedOnce { await syncWake() }
    }

    /// Executes a scheduled action with the same checks as a client request; returns "ok" or the failure message.
    private func execute(_ action: ScheduleAction) async -> String {
        let request: DaemonRequest = switch action {
        case .setLimit(let v): .setLimit(v)
        case .calibrate: .calibrate(start: true)
        case .topUp: .topUp(start: true)
        case .pause: .pause
        case .dischargeTo(let v): .discharge(to: v)
        case .lowPowerOn: .configSet(key: "power-mode.lpm", value: LowPowerModePolicy.alwaysOn.rawValue)
        case .lowPowerOff: .configSet(key: "power-mode.lpm", value: LowPowerModePolicy.alwaysOff.rawValue)
        }
        if let reason = unsupportedReason(request) { return reason }
        do {
            _ = try await perform(request, caller: Self.schedulerCaller)
            log("command", detail: "\(request)", caller: Self.schedulerCaller)
            return "ok"
        } catch let f as DaemonFailure { return f.message }
        catch let e as PolicyError { return e.description }
        catch let e as SettingsError { return e.description }
        catch { return "\(error)" }
    }

    /// Keeps exactly one wake timer, for the next task that wants one (PID D4).
    private func syncWake() async {
        guard let engine = services.schedule, let wake = services.wake else { return }
        let target = engine.nextWakeDate(now: clock()).map { $0 - Self.wakeLead }
        guard target != scheduledWake || !wakeSyncedOnce else { return }
        do {
            if let target { try await wake.scheduleWake(id: Self.wakeID, at: target) }
            else { try await wake.cancelWake(id: Self.wakeID) }
            scheduledWake = target
            wakeSyncedOnce = true
        } catch {
            log("wakeScheduleFailed", detail: "\(error)")
        }
    }

    private func scheduleCall(_ body: () throws -> Void) throws {
        do { try body() } catch let e as ScheduleError { throw DaemonFailure(.usage, e.description) }
    }

    static func isoMinute(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }

    private func require<T>(_ service: T?, _ what: String) throws -> T {
        guard let service else { throw DaemonFailure(.unsupported, "\(what) is not available in this daemon") }
        return service
    }

    // MARK: Request handling

    public func handle(data: Data, caller: CallerInfo) async -> Data {
        let response: DaemonResponse
        do {
            let request = try VChargeJSON.decoder().decode(DaemonRequest.self, from: data)
            response = await handle(request, caller: caller)
        } catch {
            response = .failure(DaemonFailure(.usage, "malformed request: \(error)"))
        }
        return (try? VChargeJSON.encoder().encode(response)) ?? Data()
    }

    public func handle(_ request: DaemonRequest, caller: CallerInfo) async -> DaemonResponse {
        if let denied = Authorizer.check(request, caller: caller, settings: settings) {
            log("denied", detail: "\(request)", caller: caller)
            return .failure(denied)
        }
        if let reason = unsupportedReason(request) {
            return .failure(DaemonFailure(.unsupported, reason))
        }
        do {
            let response = try await perform(request, caller: caller)
            if request.isWrite {
                log("command", detail: "\(request)", caller: caller)
                await tick()
            }
            return response
        } catch let f as DaemonFailure {
            return .failure(f)
        } catch let e as PolicyError {
            return .failure(DaemonFailure(e == .locked ? .locked : .preconditionFailed, e.description))
        } catch let e as SettingsError {
            return .failure(DaemonFailure(.usage, e.description))
        } catch {
            return .failure(DaemonFailure(.failure, "\(error)"))
        }
    }

    private func perform(_ request: DaemonRequest, caller: CallerInfo) async throws -> DaemonResponse {
        switch request {
        case .status:
            if lastTelemetry == nil { await tick() }
            return .status(try await snapshot())

        case .configList:
            return .config(SettingsCatalogue.all.map { ConfigEntry($0, settings: settings) })

        case .configGet(let key):
            guard let d = SettingsCatalogue.descriptor(key) else { throw SettingsError.unknownKey(key) }
            return .value(ConfigEntry(d, settings: settings))

        case .configSet(let key, let value):
            var s = settings
            try SettingsCatalogue.set(key, to: value, in: &s)
            if key == "limit" { try checkLimitSupported(s) }
            if key.hasPrefix("power-mode."), services.powerModes == nil {
                throw DaemonFailure(.unsupported, "power mode control is not available in this daemon")
            }
            let previous = settings
            try commit(s)
            if key.hasPrefix("power-mode."), previous.effectiveEnergyModes != s.effectiveEnergyModes {
                do { try await applyPowerModes() } catch { try? commit(previous); throw error }
            }
            return .value(ConfigEntry(SettingsCatalogue.descriptor(key)!, settings: settings))

        case .configReset(let key):
            var s = settings
            if let key {
                guard let d = SettingsCatalogue.descriptor(key) else { throw SettingsError.unknownKey(key) }
                try SettingsCatalogue.set(key, value: d.defaultValue, in: &s)
            } else {
                s = Settings()
            }
            try commit(s)
            return .ok(message: key.map { "\($0) reset to default" } ?? "all settings reset to defaults")

        case .configImport(let values, let dryRun):
            var s = settings
            for (key, value) in values.sorted(by: { $0.key < $1.key }) {
                try SettingsCatalogue.set(key, value: value, in: &s)
            }
            try checkLimitSupported(s)
            if !dryRun { try commit(s) }
            return .ok(message: dryRun ? "\(values.count) settings valid (dry run, nothing changed)" : "\(values.count) settings imported")

        case .setLimit(let value):
            return try await perform(.configSet(key: "limit", value: String(value)), caller: caller)

        case .pause:
            let battery = try await currentBattery()
            var s = settings
            limitBeforePause = PolicyEngine.pause(settings: &s, battery: battery)
            try checkLimitSupported(s)
            try commit(s)
            return .ok(message: "charging paused at \(s.limit)%")

        case .resume:
            guard let previous = limitBeforePause else { throw DaemonFailure(.preconditionFailed, "nothing to resume (charging was not paused with 'vcharge pause')") }
            var s = settings
            s.limit = previous
            try commit(s)
            limitBeforePause = nil
            return .ok(message: "charge limit restored to \(previous)%")

        case .discharge(let target):
            if let target {
                var s = settings
                try SettingsCatalogue.set("limit", to: String(target), in: &s)
                try checkLimitSupported(s)
                try engine.requestDischarge(settings: s, battery: try await currentBattery())
                try commit(s)
            } else {
                try engine.requestDischarge(settings: settings, battery: try await currentBattery())
            }
            return .ok(message: "discharging to \(settings.limit)%")

        case .stopDischarge:
            engine.stopDischarge()
            return .ok(message: "discharge stopped")

        case .topUp(let start):
            if start { try engine.startTopUp(battery: try await currentBattery()) } else { engine.stopTopUp() }
            return .ok(message: start ? "top up started (charging to 100% until unplugged)" : "top up stopped")

        case .calibrate(let start):
            if start { try engine.startCalibration(macOSCalibrationActive: lastMacOSCalibration) }
            else { try engine.stopCalibration(macOSCalibrationActive: lastMacOSCalibration) }
            return .ok(message: start ? "calibration started" : "calibration stopped")

        case .preventSleep(let seconds):
            engine.preventSleep(until: seconds.map { clock() + TimeInterval($0) })
            return .ok(message: seconds.map { "sleep prevented for \(Self.duration($0))" } ?? "sleep prevented indefinitely")

        case .allowSleep:
            engine.allowSleep()
            return .ok(message: "sleep allowed")

        case .setLED(let color):
            engine.setLEDOverride(color)
            return .ok(message: color.map { $0 == .system ? "MagSafe LED: automatic" : "MagSafe LED: \($0.rawValue)" } ?? "MagSafe LED: automatic")

        case .history(let metric, let sinceSeconds, let maxPoints):
            let history = try require(services.history, "battery history")
            let now = clock()
            return .history(try await history.query(metric, since: now - TimeInterval(max(0, sinceSeconds)), until: now,
                                                    maxPoints: min(max(2, maxPoints), 5000)))

        case .apps(let threshold, let includeBackground):
            let energy = try require(services.energy, "energy monitoring")
            return .apps(await energy.apps(threshold: threshold ?? settings.appsThreshold,
                                           includeBackground: includeBackground ?? settings.appsIncludeBackground))

        case .powerMode:
            return .powerMode(try await require(services.powerModes, "power mode control").read())

        case .diagnostics:
            return .diagnostics(await diagnostics())

        case .apiTokenList:
            return .apiTokens(try await require(services.apiTokens, "the HTTP API").list())

        case .apiTokenCreate(let name, let readOnly):
            let token = try await require(services.apiTokens, "the HTTP API").create(name: name, readOnly: readOnly)
            log("apiTokenCreated", detail: "name=\(name) readOnly=\(readOnly)", caller: caller)
            return .apiTokenCreated(name: name, token: token)

        case .apiTokenRevoke(let name):
            try await require(services.apiTokens, "the HTTP API").revoke(name: name)
            return .ok(message: "token '\(name)' revoked")

        case .apiCertificate:
            return .apiCertificate(sha256Fingerprint: try await require(services.apiTokens, "the HTTP API").certificateFingerprint())

        case .resetHardware:
            controlSuspended = true
            try await hardware.factoryReset()
            await services.sleep?.setPreventSystemSleep(false, reason: "VibeCharge reset")
            await services.sleep?.setPreventDisplaySleep(false, reason: "VibeCharge reset")
            sleepAssertionHeld = (false, false)
            log("hardwareReset", detail: "defaults restored; control suspended until the daemon restarts", caller: caller)
            return .ok(message: "hardware defaults restored; VibeCharge stops controlling charging until the daemon restarts")

        case .scheduleList:
            return .schedule(try require(services.schedule, "the scheduler").list(now: clock()))

        case .scheduleAdd(let task):
            let engine = try require(services.schedule, "the scheduler")
            try scheduleCall { try engine.add(task, now: self.clock()) }
            if task.wake, services.wake == nil { log("scheduleWarning", detail: "wake timers are not available; the task runs only while the Mac is awake") }
            await syncWake()
            let next = engine.list(now: clock()).first { $0.task.id == task.id }?.nextRun
            return .ok(message: "scheduled \(task.action.cliName) (\(task.recurrence.rawValue))" + (next.map { ", next run \(Self.isoMinute($0))" } ?? "") + " [id \(task.id.prefix(8))]")

        case .scheduleRemove(let id):
            let engine = try require(services.schedule, "the scheduler")
            try scheduleCall { try engine.remove(id: id) }
            await syncWake()
            return .ok(message: "scheduled task removed")

        case .scheduleSetActive(let id, let active):
            let engine = try require(services.schedule, "the scheduler")
            try scheduleCall { try engine.setActive(id: id, active: active, now: self.clock()) }
            await syncWake()
            return .ok(message: active ? "scheduled task enabled" : "scheduled task disabled")

        case .scheduleRun(let id):
            let engine = try require(services.schedule, "the scheduler")
            guard let task = engine.task(id: id) else { throw DaemonFailure(.usage, "no scheduled task '\(id)'") }
            let now = clock()
            let outcome = await execute(task.action)
            engine.recordRun(ScheduleRun(taskID: id, action: task.action, scheduledFor: now, ranAt: now, outcome: outcome, caughtUp: false))
            if outcome != "ok" { throw DaemonFailure(.failure, "task failed: \(outcome)") }
            return .ok(message: "ran \(task.action.cliName)")

        case .scheduleHistory(let limit):
            return .scheduleHistory(try require(services.schedule, "the scheduler").history(limit: max(0, limit)))

        case .events(let limit):
            var records = Array(events.suffix(max(0, limit)))
            // Uids and SSH client addresses are visible only to callers allowed to make changes (PID §14.3).
            if Authorizer.check(.pause, caller: caller, settings: settings) != nil {
                records = records.map { var r = $0; r.uid = nil; r.userName = nil; r.sshClient = nil; return r }
            }
            return .events(records)
        }
    }

    // MARK: Helpers

    /// Rejects commands and setting changes the active backend cannot enforce (PID §8.5, exit 5).
    private func unsupportedReason(_ request: DaemonRequest) -> String? {
        // OS-provided capabilities (sleep prevention) only count for requests that need exactly them; otherwise a
        // read-only charging backend must still be reported as read-only.
        let check = { (r: (what: String, needs: [ControlCapability])?) in
            let osOnly = r.map { !$0.needs.isEmpty && $0.needs.allSatisfy { $0 == .sleepPrevention } } ?? false
            return ControlRequirements.check(r, backend: self.hardware.backendName, enforces: osOnly ? self.enforces : self.hardware.enforces)
        }
        switch request {
        case .configImport(let values, _):
            for (key, value) in values.sorted(by: { $0.key < $1.key }) {
                guard let d = SettingsCatalogue.descriptor(key), d.get(settings) != value else { continue }
                if let reason = check(ControlRequirements.forSetting(key: key, newValue: value.text)) { return reason }
            }
            return nil
        case .configSet(let key, let value):
            guard let d = SettingsCatalogue.descriptor(key), d.get(settings).text != value else { return nil }
            return check(ControlRequirements.forRequest(request))
        default:
            return check(ControlRequirements.forRequest(request))
        }
    }

    private func commit(_ s: Settings) throws {
        try store.save(s)
        settings = s
    }

    private func checkLimitSupported(_ s: Settings) throws {
        if case .unsupported(let nearest) = s.validateLimit(for: hardware.limitCapability) {
            var supported = ""
            if case .nativeSteps(let steps) = hardware.limitCapability {
                supported = " (supported: \(steps.map(String.init).joined(separator: ", ")))"
            }
            throw DaemonFailure(.unsupported, "a \(s.limit)% limit is not supported by the \(hardware.backendName) backend on this Mac\(supported); nearest: \(nearest)%")
        }
    }

    private func currentBattery() async throws -> BatteryTelemetry {
        if let t = lastTelemetry { return t }
        await tick()
        guard let t = lastTelemetry else { throw DaemonFailure(.failure, "battery telemetry unavailable") }
        return t
    }

    private func log(_ kind: String, detail: String, caller: CallerInfo? = nil) {
        events.append(EventRecord(date: clock(), kind: kind, detail: detail, uid: caller?.uid, userName: caller?.userName,
                                  sshClient: caller?.sshClient))
        if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
    }

    /// What status reports. A "pause" decision while the battery is visibly draining on the adapter (macOS's native
    /// limit drains a battery that is above it) is reported as discharging, so status matches reality.
    static func reportedState(decided: ChargeState?, observed: ChargeState, backendControlsAdapter: Bool = false) -> ChargeState {
        guard let decided else { return observed }
        if decided == .pause && observed == .discharging && !backendControlsAdapter { return .discharging }
        return decided
    }

    static func duration(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60
        return h > 0 ? (m > 0 ? "\(h)h \(m)m" : "\(h)h") : "\(max(m, 1))m"
    }

    private func diagnostics() async -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var d: [String: String] = [
            "version": BuildIdentity.version,
            "schema": String(BuildIdentity.schemaVersion),
            "macos": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "backend": hardware.backendName,
            "control": hardware.canControl ? "enabled" : "read-only",
            "capabilities": enforces.names.joined(separator: ","),
            "uptimeSec": String(Int(clock().timeIntervalSince(startDate))),
            "events": String(events.count),
            "telemetry": lastTelemetry == nil ? "unavailable" : "ok",
            "macosCalibration": String(lastMacOSCalibration),
        ]
        if let hl = lastHardwareLimit { d["hardwareLimit"] = String(hl) }
        let present: [(String, Bool)] = [("history", services.history != nil), ("energy", services.energy != nil),
                                         ("powerModes", services.powerModes != nil), ("sleep", services.sleep != nil),
                                         ("wake", services.wake != nil), ("api", services.apiTokens != nil),
                                         ("schedule", services.schedule != nil)]
        d["services"] = present.filter(\.1).map(\.0).joined(separator: ",")
        return d
    }

    private func snapshot() async throws -> StatusSnapshot {
        let b = try await currentBattery()
        let d = lastDecision
        var warnings = await hardware.warnings()
        if !hardware.canControl {
            warnings.append("read-only mode: the \(hardware.backendName) backend does not control charging; settings shown are not in effect")
        }
        if let hl = lastHardwareLimit, hl != settings.limit {
            warnings.append("the limit in force on this Mac is \(hl)%, not the configured \(settings.limit)%")
        }
        if case .unsupported(let nearest) = settings.validateLimit(for: hardware.limitCapability) {
            warnings.append("configured limit \(settings.limit)% is not supported by this backend; nearest supported is \(nearest)%")
        }
        let s = settings
        let rt = engine.runtime
        let preventing = d?.preventSleep ?? false
        return StatusSnapshot(
            state: Self.reportedState(decided: hardware.canControl ? d?.state : nil, observed: ChargeState.observed(from: b),
                                      backendControlsAdapter: hardware.enforces.contains(.adapterDisable)),
            enforced: hardware.canControl,
            limit: s.limit,
            hardwareLimit: lastHardwareLimit,
            targetLimit: d?.targetLimit ?? s.limit,
            sailing: .init(enabled: s.sailingEnabled, interval: s.sailingInterval, lower: max(0, s.limit - s.sailingInterval)),
            battery: .init(percent: b.percent, hardwarePercent: b.hardwarePercent, charging: b.isCharging,
                           temperatureC: b.temperatureC, voltageV: b.voltageV, currentA: b.currentA,
                           timeRemainingMin: b.externalConnected ? b.timeToFullMin : b.timeToEmptyMin),
            adapter: .init(connected: b.externalConnected, name: b.adapter?.name, watts: b.adapter?.watts,
                           drawW: b.power?.adapterInW,
                           // Only claim the adapter is off when this backend can actually switch it off.
                           enabled: !((d?.adapterDisabled ?? false) && hardware.canControl && !controlSuspended
                                      && hardware.enforces.contains(.adapterDisable))),
            health: .init(maxCapacityPct: b.maxCapacityPercent, cycles: b.cycleCount),
            macosCalibration: .init(active: lastMacOSCalibration),
            calibrationPhase: rt.calibration,
            heatProtection: .init(enabled: s.heatEnabled, maxTempC: s.heatMaxTempC, tripped: rt.heatTrippedUntil != nil),
            sleep: .init(prevented: preventing, preventedUntil: rt.sleepPreventUntil, indefinitely: rt.sleepPreventForever),
            led: d?.led ?? .system,
            warnings: warnings,
            daemon: .init(version: BuildIdentity.version, uptimeSec: Int(clock().timeIntervalSince(startDate)),
                          backend: hardware.backendName, writesEnabled: hardware.canControl,
                          capabilities: enforces.names),
            power: b.power, designCapacitymAh: b.designCapacitymAh, fullChargeCapacitymAh: b.fullChargeCapacitymAh,
            limitSteps: { if case .nativeSteps(let steps) = hardware.limitCapability { return steps } else { return nil } }())
    }
}
