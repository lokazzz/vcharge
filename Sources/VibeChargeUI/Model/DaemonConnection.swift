import Foundation
import VibeChargeCore
import VibeChargeDaemonKit

/// Chooses how the app reaches the daemon, exactly like the CLI (`CLIContext.live()`):
/// - `VCHARGE_SIMULATED=1`: in-process daemon with a simulated battery (never touches hardware).
/// - `VCHARGE_XPC_USER=1`: XPC to a per-user development agent.
/// - default: XPC to the privileged system daemon.
public enum DaemonConnection {
    public enum Mode: Equatable, Sendable { case simulated, userAgent, privileged }

    public static func mode(environment: [String: String] = ProcessInfo.processInfo.environment) -> Mode {
        if environment["VCHARGE_SIMULATED"] == "1" { return .simulated }
        if environment["VCHARGE_XPC_USER"] == "1" { return .userAgent }
        return .privileged
    }

    public static func makeClient(environment: [String: String] = ProcessInfo.processInfo.environment) -> any DaemonClient {
        switch mode(environment: environment) {
        case .simulated: SimulatedDaemon.shared
        case .userAgent: XPCDaemonClient(privileged: false, metadata: [:])
        case .privileged: XPCDaemonClient(privileged: true, metadata: [:])
        }
    }
}

/// In-process daemon for `VCHARGE_SIMULATED=1`, demos and UI tests: a real `DaemonService` driving
/// `SimulatedHardware` with in-memory settings. Requests the service does not implement yet (history, apps,
/// power mode, schedule) are answered with synthetic data so every widget can be exercised.
public final class SimulatedDaemon: DaemonClient, @unchecked Sendable { // immutable after init; actors inside
    public static let shared = SimulatedDaemon()

    public let hardware: SimulatedHardware
    public let service: DaemonService
    private let inner: InProcessClient
    private let extras: SimulatedExtras

    public init(hardware: SimulatedHardware = SimulatedHardware(),
                settings: Settings = Settings(),
                caller: CallerInfo = CallerInfo(uid: 501, userName: nil, isAdmin: true),
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.hardware = hardware
        self.service = DaemonService(hardware: hardware, store: MemorySettingsStore(settings), clock: clock)
        self.inner = InProcessClient(service: service, caller: caller)
        self.extras = SimulatedExtras(clock: clock)
    }

    public func send(_ request: DaemonRequest) async throws -> DaemonResponse {
        if let answer = await extras.answer(request, hardware: hardware) { return answer }
        if request == .status { await service.tick() }
        return try await inner.send(request)
    }
}

/// Synthetic data for daemon features that are not implemented in `DaemonService` yet.
actor SimulatedExtras {
    private let clock: @Sendable () -> Date
    private var tasks: [ScheduleTask] = []
    private var lpm = false

    init(clock: @escaping @Sendable () -> Date) { self.clock = clock }

    func answer(_ request: DaemonRequest, hardware: SimulatedHardware) async -> DaemonResponse? {
        switch request {
        case .history(let metric, let since, let maxPoints):
            return .history(Self.series(metric, now: clock(), since: since, maxPoints: maxPoints, battery: await hardware.battery))
        case .apps(_, let includeBackground):
            let all = [
                EnergyApp(pid: 90_001, name: "Video Editor", bundleID: "com.example.editor", energyImpact: 62.5, isBackground: false),
                EnergyApp(pid: 90_002, name: "Web Browser", bundleID: "com.example.browser", energyImpact: 21.3, isBackground: false),
                EnergyApp(pid: 90_003, name: "Indexer", bundleID: nil, energyImpact: 12.0, isBackground: true),
            ]
            return .apps(includeBackground == true ? all : all.filter { !$0.isBackground })
        case .powerMode:
            return .powerMode(PowerModeState(lowPowerOnBattery: lpm, lowPowerOnAdapter: false, supportsHighPower: false,
                                             energyModeBattery: nil, energyModeAdapter: nil))
        case .scheduleList:
            return .schedule(tasks.map { ScheduleEntry(task: $0, nextRun: $0.active ? max($0.start, clock()) : nil) })
        case .scheduleAdd(let task):
            tasks.append(task)
            return .ok(message: "task \(task.id.prefix(8)) added")
        case .scheduleRemove(let id):
            guard tasks.contains(where: { $0.id == id }) else { return .failure(DaemonFailure(.usage, "no task with id \(id)")) }
            tasks.removeAll { $0.id == id }
            return .ok(message: "task removed")
        case .scheduleSetActive(let id, let active):
            guard let i = tasks.firstIndex(where: { $0.id == id }) else { return .failure(DaemonFailure(.usage, "no task with id \(id)")) }
            tasks[i].active = active
            return .ok(message: active ? "task enabled" : "task disabled")
        case .scheduleHistory:
            return .scheduleHistory([])
        default:
            return nil
        }
    }

    static func series(_ metric: HistoryMetric, now: Date, since: Int, maxPoints: Int, battery: BatteryTelemetry) -> HistorySeries {
        let n = max(2, min(maxPoints, 96))
        let step = Double(since) / Double(n - 1)
        let points = (0..<n).map { i -> HistoryPoint in
            let t = Double(i) / Double(n - 1)
            let wave = sin(t * .pi * 4)
            let value: Double = switch metric {
            case .level: min(100, max(5, Double(battery.percent) - 18 * wave))
            case .temperature: (battery.temperatureC ?? 31) + 2.5 * wave
            case .power: 12 * wave
            case .systemLoad: 9 + 5 * abs(wave)
            case .adapterPower: 30 + 10 * wave
            case .capacity: Double(battery.maxCapacityPercent ?? 90) + (1 - t)
            case .cycles: Double(battery.cycleCount ?? 100) - (1 - t) * 3
            }
            return HistoryPoint(date: now.addingTimeInterval(-Double(since) + Double(i) * step), value: value)
        }
        return HistorySeries(metric: metric, points: points)
    }
}
