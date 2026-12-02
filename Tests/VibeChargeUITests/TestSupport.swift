import Foundation
import VibeChargeCore
import VibeChargeDaemonKit
@testable import VibeChargeUI

/// Scriptable fake daemon: records every request and answers from a handler.
final class FakeDaemonClient: DaemonClient, @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var _requests: [DaemonRequest] = []
    private var handler: @Sendable (DaemonRequest) throws -> DaemonResponse

    init(_ handler: @escaping @Sendable (DaemonRequest) throws -> DaemonResponse = FakeDaemonClient.standard()) {
        self.handler = handler
    }

    var requests: [DaemonRequest] { lock.withLock { _requests } }
    var writeRequests: [DaemonRequest] { requests.filter(\.isWrite) }

    func setHandler(_ h: @escaping @Sendable (DaemonRequest) throws -> DaemonResponse) { lock.withLock { handler = h } }
    func reset() { lock.withLock { _requests = [] } }

    func send(_ request: DaemonRequest) async throws -> DaemonResponse {
        let h = lock.withLock { _requests.append(request); return handler }
        return try h(request)
    }

    /// Status for `.status`, the catalogue for `.configList`, `.ok` for writes, unsupported for data requests.
    static func standard(status: StatusSnapshot = Fixtures.status()) -> @Sendable (DaemonRequest) throws -> DaemonResponse {
        { request in
            switch request {
            case .status: return .status(status)
            case .configList: return .config(SettingsCatalogue.all.map { ConfigEntry($0, settings: Settings()) })
            case .configSet(let key, let value):
                var s = Settings()
                try SettingsCatalogue.set(key, to: value, in: &s)
                return .value(ConfigEntry(SettingsCatalogue.descriptor(key)!, settings: s))
            case .history, .apps, .powerMode, .scheduleList:
                return .failure(DaemonFailure(.unsupported, "not implemented yet in this build"))
            default: return .ok(message: "ok")
            }
        }
    }
}

enum Fixtures {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func status(state: ChargeState = .charging, percent: Int = 72, limit: Int = 80, enforced: Bool = true,
                       sailing: Bool = false, plugged: Bool = true, charging: Bool = true,
                       calibration: CalibrationPhase? = nil, macOSCalibration: Bool = false, heatTripped: Bool = false,
                       power: PowerFlow? = PowerFlow(adapterInW: 35, batteryW: 22.7, systemLoadW: 12.3),
                       backend: String = "simulated", sleepUntil: Date? = nil, sleepForever: Bool = false) -> StatusSnapshot {
        StatusSnapshot(
            state: state, enforced: enforced, limit: limit, hardwareLimit: nil, targetLimit: limit,
            sailing: .init(enabled: sailing, interval: 5, lower: limit - 5),
            battery: .init(percent: percent, hardwarePercent: percent - 2, charging: charging, temperatureC: 31.4,
                           voltageV: 12.61, currentA: charging ? 1.8 : -0.9, timeRemainingMin: 65),
            adapter: .init(connected: plugged, name: "USB-C Power Adapter", watts: plugged ? 70 : nil, drawW: plugged ? 35 : nil, enabled: true),
            health: .init(maxCapacityPct: 91, cycles: 412),
            macosCalibration: .init(active: macOSCalibration),
            calibrationPhase: calibration,
            heatProtection: .init(enabled: true, maxTempC: 35, tripped: heatTripped),
            sleep: .init(prevented: sleepUntil != nil || sleepForever, preventedUntil: sleepUntil, indefinitely: sleepForever),
            led: .green, warnings: [],
            daemon: .init(version: "1.0.0", uptimeSec: 273_600, backend: backend, writesEnabled: enforced,
                          capabilities: enforced ? ["target-limit", "charge-inhibit"] : []),
            power: power, designCapacitymAh: 4_382, fullChargeCapacitymAh: 3_990)
    }

    static let caller = CallerInfo(uid: 501, userName: nil, isAdmin: true)

    /// In-memory storage: tests never write to the user's Preferences.
    static func defaults() -> MemoryStorage { MemoryStorage() }

    @MainActor
    static func model(client: any DaemonClient, defaults: UISettingsStorage? = nil, lowPower: Bool = false,
                      notifier: RecordingNotifier = RecordingNotifier(), terminator: AppTerminating = FakeTerminator()) -> AppModel {
        AppModel(client: client, settings: UISettings(defaults: defaults ?? Self.defaults()), notifier: notifier,
                 terminator: terminator, session: nil, lowPowerMode: { lowPower }, clock: { now })
    }
}

@MainActor
final class FakeTerminator: AppTerminating {
    var quittable: Set<Int32> = [90_001]
    var quit: [Int32] = []
    func canQuit(pid: Int32) -> Bool { quittable.contains(pid) }
    func quit(pid: Int32) -> Bool {
        guard quittable.contains(pid) else { return false }
        quit.append(pid)
        return true
    }
}

struct ThrowingClient: DaemonClient {
    func send(_ request: DaemonRequest) async throws -> DaemonResponse {
        throw DaemonFailure(.daemonUnreachable, "cannot reach the VibeCharge daemon (com.example.vibecharge.daemon)")
    }
}

/// In-memory `UISettingsStorage` with the UserDefaults-style getters tests assert on.
final class MemoryStorage: UISettingsStorage {
    private var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func string(forKey key: String) -> String? { values[key] as? String }
    func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
}
