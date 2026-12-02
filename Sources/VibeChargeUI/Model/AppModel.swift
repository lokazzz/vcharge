import Foundation
import VibeChargeCore
import VibeChargeDaemonKit

public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    /// The daemon could not be reached; the message is the friendly text shown in the banner.
    case unreachable(String)

    public var isConnected: Bool { self == .connected }
}

/// A transient message shown at the top of the popover, dashboard and settings.
public struct Banner: Equatable, Identifiable, Sendable {
    public enum Kind: Sendable { case notAvailable, permission, precondition, locked, error, info }
    public var kind: Kind
    public var title: String
    public var message: String
    public var id: String { "\(kind)|\(title)|\(message)" }

    public init(kind: Kind, title: String, message: String) { self.kind = kind; self.title = title; self.message = message }

    /// PID §6.6 exit codes → user-facing banner. `.unsupported` is always "Not available on this Mac".
    public init(failure f: DaemonFailure) {
        switch f.code {
        case .unsupported: self.init(kind: .notAvailable, title: AppModel.notAvailableTitle, message: f.message)
        case .permissionDenied: self.init(kind: .permission, title: "Permission denied", message: f.message)
        case .preconditionFailed: self.init(kind: .precondition, title: "Can't do that right now", message: f.message)
        case .locked: self.init(kind: .locked, title: "Locked during macOS calibration", message: f.message)
        case .usage: self.init(kind: .error, title: "Invalid value", message: f.message)
        default: self.init(kind: .error, title: "Something went wrong", message: f.message)
        }
    }
}

/// Optional daemon data that is fetched only while a visible view needs it.
public enum DataFeature: String, CaseIterable, Sendable {
    case history, apps, powerMode, schedule
}

public enum Availability: Equatable, Sendable {
    case unknown, available
    /// The daemon answered `.unsupported`; the message explains why.
    case unavailable(String)
}

/// The app's single source of truth. A thin client of the daemon (PID §7.1): it polls status, and every
/// action is a `DaemonRequest` sent through the injected client.
@MainActor
public final class AppModel: ObservableObject {
    nonisolated public static let notAvailableTitle = "Not available on this Mac"
    nonisolated public static let unreachableTitle = "Can't reach the VibeCharge daemon"
    nonisolated public static let unreachableHint = "Run `vcharge doctor` in Terminal to find out why."

    @Published public private(set) var status: StatusSnapshot?
    @Published public private(set) var connection: ConnectionState = .connecting
    @Published public var banner: Banner?
    @Published public private(set) var history: [HistoryMetric: HistorySeries] = [:]
    @Published public private(set) var apps: [EnergyApp] = []
    @Published public private(set) var powerMode: PowerModeState?
    @Published public private(set) var schedule: [ScheduleEntry] = []
    @Published public private(set) var config: [String: ConfigEntry] = [:]
    @Published public private(set) var availability: [DataFeature: Availability] = [:]
    @Published public private(set) var lowPowerMode = false
    @Published public private(set) var busy = false
    @Published public private(set) var lastUpdated: Date?
    /// Set by views so the model fetches data they need.
    @Published public var dashboardVisible = false
    @Published public var automationsVisible = false

    public let settings: UISettings
    public let terminator: AppTerminating
    private let client: any DaemonClient
    private let notifier: UserNotifying
    private let session: SessionHelper?
    private let lowPowerProvider: @MainActor () -> Bool
    private let clock: () -> Date
    private var pollTask: Task<Void, Never>?
    private var lastFetch: [DataFeature: Date] = [:]
    private var lastConfigFetch: Date?

    public var historyWindowSeconds = 24 * 3600
    public var historyMaxPoints = 120
    static let historyRefresh: TimeInterval = 60
    static let scheduleRefresh: TimeInterval = 30
    static let configRefresh: TimeInterval = 30
    static let unavailableRetry: TimeInterval = 120

    public init(client: any DaemonClient,
                settings: UISettings,
                notifier: UserNotifying = SystemNotifier(),
                terminator: AppTerminating = WorkspaceAppTerminator(),
                session: SessionHelper? = nil,
                lowPowerMode: @escaping @MainActor () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
                clock: @escaping () -> Date = Date.init) {
        self.client = client
        self.settings = settings
        self.notifier = notifier
        self.terminator = terminator
        self.session = session
        self.lowPowerProvider = lowPowerMode
        self.clock = clock
    }

    // MARK: Derived state

    /// PID §8.5: the backend cannot enforce the policy; settings are not in effect.
    public var isReadOnly: Bool { status.map { !$0.enforced } ?? false }

    public var menuBarLabel: MenuBarLabelModel {
        MenuBarLabelModel.make(status: status, iconStyle: settings.iconStyle, showPercentage: settings.showPercentage,
                               lpmTint: settings.lpmTint, items: settings.items, spacing: settings.spacing,
                               lowPowerMode: lowPowerMode)
    }

    public var popoverWidgets: [PopoverWidget] { PopoverComposer.widgets(layout: settings.popoverLayout, status: status) }

    public func configValue(_ key: String) -> SettingValue? { config[key]?.value }

    public func configBool(_ key: String) -> Bool? {
        if case .bool(let b) = configValue(key) { return b }
        return nil
    }

    public func availability(of feature: DataFeature) -> Availability { availability[feature] ?? .unknown }

    // MARK: Polling

    /// Starts polling every `ui.menubar.update-interval` seconds.
    public func start() {
        guard pollTask == nil else { return }
        session?.start()
        notifier.requestAuthorization()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let model = self else { return }
                await model.refresh()
                let seconds = UInt64(model.settings.updateInterval)
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            }
        }
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        session?.stop()
    }

    /// One poll: status, then config and any optional data a visible view needs.
    public func refresh(force: Bool = false) async {
        lowPowerMode = lowPowerProvider()
        await refreshStatus()
        guard connection.isConnected else { return }
        let now = clock()
        if force || lastConfigFetch.map({ now.timeIntervalSince($0) >= Self.configRefresh }) ?? true {
            await refreshConfig()
        }
        for feature in neededFeatures() where force || isDue(feature, now: now) {
            await fetch(feature)
        }
        session?.update(status: status, config: config.mapValues(\.value))
    }

    public func refreshStatus() async {
        switch await call(.status) {
        case .response(.status(let s)):
            let previous = status
            status = s
            connection = .connected
            lastUpdated = clock()
            for notice in StatusEventDetector.notices(previous: previous, current: s) { notifier.post(notice) }
        case .response:
            connection = .connected
        case .failure(let f):
            // The daemon answered but could not produce a status (e.g. telemetry unavailable).
            connection = .connected
            banner = Banner(failure: f)
        case .unreachable(let message):
            connection = .unreachable(message)
        }
    }

    public func refreshConfig() async {
        if case .response(.config(let entries)) = await call(.configList) {
            config = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { $1 })
            lastConfigFetch = clock()
        }
    }

    /// Features needed by what is currently visible (popover layout, dashboard, settings).
    public func neededFeatures() -> [DataFeature] {
        let layout = popoverWidgets.map(\.kind)
        var out: [DataFeature] = []
        if layout.contains(where: \.isGraph) || dashboardVisible { out.append(.history) }
        if layout.contains(.highUsageApps) || dashboardVisible { out.append(.apps) }
        if layout.contains(.powerMode) || dashboardVisible { out.append(.powerMode) }
        if automationsVisible { out.append(.schedule) }
        return out
    }

    /// History metrics needed by the graphs on screen.
    public func neededMetrics() -> [HistoryMetric] {
        var metrics = popoverWidgets.compactMap(\.kind.metric)
        if dashboardVisible { metrics += [.level, .systemLoad] }
        var seen = Set<HistoryMetric>()
        return metrics.filter { seen.insert($0).inserted }
    }

    private func isDue(_ feature: DataFeature, now: Date) -> Bool {
        guard let last = lastFetch[feature] else { return true }
        let age = now.timeIntervalSince(last)
        if case .unavailable = availability(of: feature) { return age >= Self.unavailableRetry }
        switch feature {
        case .history: return age >= Self.historyRefresh || neededMetrics().contains { history[$0] == nil }
        case .schedule: return age >= Self.scheduleRefresh
        case .apps, .powerMode: return true
        }
    }

    public func fetch(_ feature: DataFeature) async {
        lastFetch[feature] = clock()
        switch feature {
        case .history:
            for metric in neededMetrics() {
                let r = await call(.history(metric: metric, sinceSeconds: historyWindowSeconds, maxPoints: historyMaxPoints))
                if case .response(.history(let series)) = r { history[metric] = series }
                guard record(r, for: feature) else { return }
            }
        case .apps:
            let r = await call(.apps(threshold: nil, includeBackground: nil))
            if case .response(.apps(let list)) = r { apps = list.sorted { $0.energyImpact > $1.energyImpact } }
            record(r, for: feature)
        case .powerMode:
            let r = await call(.powerMode)
            if case .response(.powerMode(let pm)) = r { powerMode = pm }
            record(r, for: feature)
        case .schedule:
            let r = await call(.scheduleList)
            if case .response(.schedule(let entries)) = r { schedule = entries }
            record(r, for: feature)
        }
    }

    /// Unsupported data is shown inside the widget ("Not available on this Mac"), never as a global error.
    @discardableResult
    private func record(_ outcome: Outcome, for feature: DataFeature) -> Bool {
        switch outcome {
        case .response: availability[feature] = .available; return true
        case .failure(let f) where f.code == .unsupported: availability[feature] = .unavailable(f.message); return false
        case .failure(let f): banner = Banner(failure: f); return false
        case .unreachable(let m): connection = .unreachable(m); return false
        }
    }

    // MARK: Actions (each is exactly one daemon request; see `perform`)

    public func setLimit(_ value: Int) async { await perform(.setLimit(value)) }
    public func pauseCharging() async { await perform(.pause) }
    public func resumeCharging() async { await perform(.resume) }
    public func discharge(to target: Int? = nil) async { await perform(.discharge(to: target)) }
    public func stopDischarge() async { await perform(.stopDischarge) }
    public func topUp(start: Bool) async { await perform(.topUp(start: start)) }
    public func calibrate(start: Bool) async { await perform(.calibrate(start: start)) }
    /// nil = indefinitely (PID F14).
    public func preventSleep(seconds: Int?) async { await perform(.preventSleep(seconds: seconds)) }
    public func allowSleep() async { await perform(.allowSleep) }
    public func setConfig(_ key: String, _ value: String) async { await perform(.configSet(key: key, value: value)) }
    public func resetConfig(_ key: String?) async { await perform(.configReset(key: key)) }
    public func setLowPowerMode(_ on: Bool) async {
        await perform(.configSet(key: "power-mode.lpm", value: (on ? LowPowerModePolicy.alwaysOn : .alwaysOff).rawValue))
    }
    public func addSchedule(_ task: ScheduleTask) async { await perform(.scheduleAdd(task)) }
    public func removeSchedule(id: String) async { await perform(.scheduleRemove(id: id)) }
    public func setScheduleActive(id: String, active: Bool) async { await perform(.scheduleSetActive(id: id, active: active)) }

    /// "Start/Stop Charging" (right-click action, F22): pause while charging, otherwise resume.
    public func toggleCharging() async {
        if status?.state == .charging || status?.state == .topup { await pauseCharging() } else { await resumeCharging() }
    }

    public func toggleLowPowerMode() async { await setLowPowerMode(!lowPowerMode) }

    /// Quits one of the user's own apps (F20).
    public func quit(_ app: EnergyApp) {
        guard terminator.quit(pid: app.pid) else {
            banner = Banner(kind: .error, title: "Can't quit \(app.name)", message: "Only your own apps can be quit from VibeCharge.")
            return
        }
        apps.removeAll { $0.pid == app.pid }
    }

    /// Sends a write request. Failures become banners: `.unsupported` → "Not available on this Mac".
    @discardableResult
    public func perform(_ request: DaemonRequest) async -> Bool {
        busy = true
        defer { busy = false }
        switch await call(request) {
        case .response(let r):
            if case .value(let entry) = r { config[entry.key] = entry }
            if case .ok(let message?) = r { banner = Banner(kind: .info, title: "Done", message: message) }
            await refreshStatus()
            if case .configSet = request { await refreshConfig() }
            if case .configReset = request { await refreshConfig() }
            if request.isSchedule { await fetch(.schedule) }
            return true
        case .failure(let f):
            banner = Banner(failure: f)
            return false
        case .unreachable(let m):
            connection = .unreachable(m)
            return false
        }
    }

    public func dismissBanner() { banner = nil }

    // MARK: Transport

    enum Outcome {
        case response(DaemonResponse)
        case failure(DaemonFailure)
        case unreachable(String)
    }

    private func call(_ request: DaemonRequest) async -> Outcome {
        do {
            let response = try await client.send(request)
            if case .failure(let f) = response {
                return f.code == .daemonUnreachable ? .unreachable(Self.unreachableMessage(f.message)) : .failure(f)
            }
            return .response(response)
        } catch let f as DaemonFailure {
            return f.code == .daemonUnreachable ? .unreachable(Self.unreachableMessage(f.message)) : .failure(f)
        } catch {
            return .unreachable(Self.unreachableMessage(error.localizedDescription))
        }
    }

    nonisolated static func unreachableMessage(_ detail: String) -> String {
        "VibeCharge's background service is not responding, so charging can't be shown or changed. \(unreachableHint)"
            + (detail.isEmpty ? "" : "\n\nDetails: \(detail)")
    }
}

extension DaemonRequest {
    var isSchedule: Bool {
        switch self {
        case .scheduleAdd, .scheduleRemove, .scheduleSetActive, .scheduleRun: true
        default: false
        }
    }
}
