import Foundation

/// Identity constants. The reverse-DNS prefix is a neutral placeholder; release packaging
/// substitutes the real prefix from the git-ignored Config/Local.xcconfig (PID §14.2).
public enum BuildIdentity {
    public static let version = "0.1.0"
    public static let schemaVersion = 1
    /// Resolution order: `VCHARGE_MACH_SERVICE` (set in the daemon's plist and for development), then the app bundle's
    /// `VCMachServiceName` (the CLI lives in `VibeCharge.app/Contents/MacOS`, also when reached through a symlink),
    /// then the placeholder.
    public static let machServiceName: String =
        ProcessInfo.processInfo.environment["VCHARGE_MACH_SERVICE"]
        ?? bundleServiceName()
        ?? "com.example.vibecharge.daemon"

    /// `VCMachServiceName` from the enclosing app's Info.plist. `Bundle.main` does not follow symlinks (e.g.
    /// `/usr/local/bin/vcharge` → `VibeCharge.app/Contents/MacOS/vcharge`), so resolve the real executable first.
    static func bundleServiceName() -> String? {
        let key = "VCMachServiceName"
        if let v = Bundle.main.object(forInfoDictionaryKey: key) as? String { return v }
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let exe = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return appServiceName(executable: exe)
    }

    /// For `<App>.app/Contents/MacOS/<exe>`, reads `VCMachServiceName` from `<App>.app`'s Info.plist.
    static func appServiceName(executable exe: URL) -> String? {
        let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", exe.deletingLastPathComponent().lastPathComponent == "MacOS" else { return nil }
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return dict["VCMachServiceName"] as? String
    }
}

// MARK: - Exit codes (PID §6.6)

public enum VChargeExitCode: Int32, Codable, Sendable, CaseIterable {
    case success = 0, failure = 1, usage = 2, daemonUnreachable = 3, permissionDenied = 4
    case unsupported = 5, preconditionFailed = 6, locked = 7
}

// MARK: - Requests and responses
// The transport only moves JSON-encoded `DaemonRequest` / `DaemonResponse` values, which keeps
// the in-process, XPC and (later) HTTP transports identical.

public enum DaemonRequest: Codable, Sendable, Equatable {
    case status
    case configList
    case configGet(key: String)
    case configSet(key: String, value: String)
    case configReset(key: String?)
    case configImport(settings: [String: SettingValue], dryRun: Bool)
    case setLimit(Int)
    case pause
    case resume
    case discharge(to: Int?)
    case stopDischarge
    case topUp(start: Bool)
    case calibrate(start: Bool)
    case preventSleep(seconds: Int?)   // nil = indefinitely
    case allowSleep
    case events(limit: Int)
    // Schedule (F08)
    case scheduleList
    case scheduleAdd(ScheduleTask)
    case scheduleRemove(id: String)
    case scheduleSetActive(id: String, active: Bool)
    case scheduleRun(id: String)
    case scheduleHistory(limit: Int)
    // Data (F20, F21, F23)
    case history(metric: HistoryMetric, sinceSeconds: Int, maxPoints: Int)
    case apps(threshold: AppsThreshold?, includeBackground: Bool?)
    case powerMode
    // Diagnostics
    case diagnostics
    // MagSafe LED manual override (F10): nil = automatic (follow the policy)
    case setLED(LEDColor?)
    // Local HTTP API tokens and certificate (PID §6.8). Token secrets are only ever returned once, by create.
    case apiTokenList
    case apiTokenCreate(name: String, readOnly: Bool)
    case apiTokenRevoke(name: String)
    case apiCertificate
    /// Before uninstalling: restore charging and undo persistent hardware state, then stop controlling until restart.
    case resetHardware

    /// Requests that change state require write authorisation (PID §6.5).
    public var isWrite: Bool {
        switch self {
        case .status, .configList, .configGet, .events, .scheduleList, .scheduleHistory,
             .history, .apps, .powerMode, .diagnostics: false
        // Listing token names and the certificate fingerprint is harmless, but the API is an administrative surface.
        case .apiTokenList, .apiCertificate: true
        default: true
        }
    }
}

/// Who is calling. The daemon derives `uid`/`isAdmin` itself from the connection (never trusts the client);
/// `sshClient` and `tty` are informational metadata supplied by the CLI for the audit log.
public struct CallerInfo: Codable, Sendable, Equatable {
    public var uid: UInt32
    public var userName: String?
    public var isAdmin: Bool
    public var sshClient: String?
    public var tty: String?

    public init(uid: UInt32, userName: String? = nil, isAdmin: Bool, sshClient: String? = nil, tty: String? = nil) {
        self.uid = uid; self.userName = userName; self.isAdmin = isAdmin; self.sshClient = sshClient; self.tty = tty
    }
}

public struct DaemonFailure: Codable, Sendable, Equatable, Error, CustomStringConvertible {
    public var code: VChargeExitCode
    public var message: String
    public init(_ code: VChargeExitCode, _ message: String) { self.code = code; self.message = message }
    public var description: String { message }
}

public enum DaemonResponse: Codable, Sendable, Equatable {
    case status(StatusSnapshot)
    case config([ConfigEntry])
    case value(ConfigEntry)
    case ok(message: String?)
    case events([EventRecord])
    case schedule([ScheduleEntry])
    case scheduleHistory([ScheduleRun])
    case history(HistorySeries)
    case apps([EnergyApp])
    case powerMode(PowerModeState)
    case diagnostics([String: String])
    case apiTokens([APITokenInfo])
    /// The plaintext token; shown once and never stored by the daemon.
    case apiTokenCreated(name: String, token: String)
    case apiCertificate(sha256Fingerprint: String?)
    case failure(DaemonFailure)
}

/// A local HTTP API token, without its secret.
public struct APITokenInfo: Codable, Sendable, Equatable {
    public var name: String
    public var readOnly: Bool
    public var created: Date
    public var lastUsed: Date?
    public init(name: String, readOnly: Bool, created: Date, lastUsed: Date? = nil) {
        self.name = name; self.readOnly = readOnly; self.created = created; self.lastUsed = lastUsed
    }
}

public struct ConfigEntry: Codable, Sendable, Equatable {
    public var key: String
    public var value: SettingValue
    public var defaultValue: SettingValue
    public var expected: String
    public var feature: String
    public var summary: String

    public init(_ d: SettingDescriptor, settings: Settings) {
        key = d.key; value = d.get(settings); defaultValue = d.defaultValue
        expected = d.expected; feature = d.feature; summary = d.summary
    }
}

public struct EventRecord: Codable, Sendable, Equatable {
    public var date: Date
    public var kind: String
    public var detail: String
    public var uid: UInt32?
    /// Account name, or "token:<name>" for HTTP API callers, "schedule" for the scheduler.
    public var userName: String?
    /// SSH client address (`SSH_CONNECTION`) or "http:<ip>" for HTTP API callers.
    public var sshClient: String?

    public init(date: Date, kind: String, detail: String, uid: UInt32? = nil, userName: String? = nil, sshClient: String? = nil) {
        self.date = date; self.kind = kind; self.detail = detail; self.uid = uid; self.userName = userName; self.sshClient = sshClient
    }
}

// MARK: - Status snapshot (PID §6.3, schema 1)

public struct StatusSnapshot: Codable, Sendable, Equatable {
    public struct Sailing: Codable, Sendable, Equatable {
        public var enabled: Bool, interval: Int, lower: Int
        public init(enabled: Bool, interval: Int, lower: Int) { self.enabled = enabled; self.interval = interval; self.lower = lower }
    }
    public struct Battery: Codable, Sendable, Equatable {
        public var percent: Int
        public var hardwarePercent: Int?
        public var charging: Bool
        public var temperatureC: Double?
        public var voltageV: Double?
        public var currentA: Double?
        public var timeRemainingMin: Int?
        public init(percent: Int, hardwarePercent: Int?, charging: Bool, temperatureC: Double?, voltageV: Double?, currentA: Double?, timeRemainingMin: Int?) {
            self.percent = percent; self.hardwarePercent = hardwarePercent; self.charging = charging
            self.temperatureC = temperatureC; self.voltageV = voltageV; self.currentA = currentA; self.timeRemainingMin = timeRemainingMin
        }
    }
    public struct Adapter: Codable, Sendable, Equatable {
        public var connected: Bool
        public var name: String?
        public var watts: Int?
        public var drawW: Double?
        public var enabled: Bool
        public init(connected: Bool, name: String?, watts: Int?, drawW: Double?, enabled: Bool) {
            self.connected = connected; self.name = name; self.watts = watts; self.drawW = drawW; self.enabled = enabled
        }
    }
    public struct Health: Codable, Sendable, Equatable {
        public var maxCapacityPct: Int?, cycles: Int?
        /// "normal" or "service recommended" (below 80% of design capacity, as macOS reports it).
        public var condition: String?
        public init(maxCapacityPct: Int?, cycles: Int?, condition: String? = nil) {
            self.maxCapacityPct = maxCapacityPct; self.cycles = cycles
            self.condition = condition ?? maxCapacityPct.map { $0 >= 80 ? "normal" : "service recommended" }
        }
    }
    public struct MacOSCalibration: Codable, Sendable, Equatable {
        public var active: Bool
        public init(active: Bool) { self.active = active }
    }
    public struct Heat: Codable, Sendable, Equatable {
        public var enabled: Bool, maxTempC: Int, tripped: Bool
        public init(enabled: Bool, maxTempC: Int, tripped: Bool) { self.enabled = enabled; self.maxTempC = maxTempC; self.tripped = tripped }
    }
    public struct Sleep: Codable, Sendable, Equatable {
        public var prevented: Bool, preventedUntil: Date?, indefinitely: Bool
        public init(prevented: Bool, preventedUntil: Date?, indefinitely: Bool) { self.prevented = prevented; self.preventedUntil = preventedUntil; self.indefinitely = indefinitely }
    }
    public struct Daemon: Codable, Sendable, Equatable {
        public var version: String, uptimeSec: Int, backend: String, writesEnabled: Bool, capabilities: [String]
        public init(version: String, uptimeSec: Int, backend: String, writesEnabled: Bool, capabilities: [String]) {
            self.version = version; self.uptimeSec = uptimeSec; self.backend = backend
            self.writesEnabled = writesEnabled; self.capabilities = capabilities
        }
    }

    public var schema: Int
    /// What the Mac is doing. When `enforced` is false this is observed from telemetry, not the policy's intent.
    public var state: ChargeState
    /// False when the backend cannot enforce the policy (read-only); settings are then not in effect.
    public var enforced: Bool
    public var limit: Int
    /// The limit actually in force on the Mac (e.g. macOS's own limit), when readable.
    public var hardwareLimit: Int?
    public var targetLimit: Int
    public var sailing: Sailing
    public var battery: Battery
    public var adapter: Adapter
    public var health: Health
    public var macosCalibration: MacOSCalibration
    public var calibrationPhase: CalibrationPhase?
    public var heatProtection: Heat
    public var sleep: Sleep
    public var led: LEDColor
    public var warnings: [String]
    public var daemon: Daemon
    /// Power flow in watts (F21); nil when not reported by the hardware.
    public var power: PowerFlow?
    public var designCapacitymAh: Int?
    public var fullChargeCapacitymAh: Int?
    /// Limits the backend accepts; nil = any whole percent 20…100 (PID F01).
    public var limitSteps: [Int]?

    public init(schema: Int = BuildIdentity.schemaVersion, state: ChargeState, enforced: Bool, limit: Int, hardwareLimit: Int?, targetLimit: Int,
                sailing: Sailing, battery: Battery, adapter: Adapter, health: Health,
                macosCalibration: MacOSCalibration, calibrationPhase: CalibrationPhase?, heatProtection: Heat,
                sleep: Sleep, led: LEDColor, warnings: [String], daemon: Daemon,
                power: PowerFlow? = nil, designCapacitymAh: Int? = nil, fullChargeCapacitymAh: Int? = nil,
                limitSteps: [Int]? = nil) {
        self.schema = schema; self.state = state; self.enforced = enforced; self.limit = limit
        self.hardwareLimit = hardwareLimit; self.targetLimit = targetLimit
        self.sailing = sailing; self.battery = battery; self.adapter = adapter; self.health = health
        self.macosCalibration = macosCalibration; self.calibrationPhase = calibrationPhase
        self.heatProtection = heatProtection; self.sleep = sleep; self.led = led
        self.warnings = warnings; self.daemon = daemon
        self.power = power; self.designCapacitymAh = designCapacitymAh; self.fullChargeCapacitymAh = fullChargeCapacitymAh
        self.limitSteps = limitSteps
    }
}

// MARK: - JSON coding shared by all transports and the CLI

public enum VChargeJSON {
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
