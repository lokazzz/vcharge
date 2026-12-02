import ArgumentParser
import Foundation
import VibeChargeCore
import VibeChargeDaemonKit

// Commands added in Phase 2–6: energy, hardware, history, diagnostics, HTTP API, daemon lifecycle (PID §6.2).

// MARK: - power-mode (F19)

struct PowerModeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "power-mode", abstract: "Low Power / High Power mode per power source.",
                                                    subcommands: [Get.self, Set.self], defaultSubcommand: Get.self)

    struct Get: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            guard case .powerMode(let p) = try await CLI.send(.powerMode, json: output.json) else { return }
            if output.json { try CLI.printJSON(p); return }
            func lpm(_ v: Bool?) -> String { v.map { $0 ? "on" : "off" } ?? "unknown" }
            let hpm = p.supportsHighPower
            CLI.ctx.stdout("battery: low power \(lpm(p.lowPowerOnBattery))" + (hpm ? (p.energyModeBattery.map { ", energy mode \($0.rawValue)" } ?? "") : ""))
            CLI.ctx.stdout("adapter: low power \(lpm(p.lowPowerOnAdapter))" + (hpm ? (p.energyModeAdapter.map { ", energy mode \($0.rawValue)" } ?? "") : ""))
            CLI.ctx.stdout("high power mode: " + (p.supportsHighPower ? "supported" : "not supported on this Mac"))
        }
    }

    struct Set: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Set the energy mode (auto, low or high) for a power source.")
        @OptionGroup var output: OutputOptions
        @Argument(help: "auto, low or high") var mode: String
        @Option(help: "battery, adapter or all") var source = "all"
        func run() async throws {
            guard EnergyMode(rawValue: mode) != nil else { throw ValidationError("mode must be auto, low or high") }
            let keys: [String]
            switch source {
            case "battery": keys = ["power-mode.battery"]
            case "adapter": keys = ["power-mode.adapter"]
            case "all": keys = ["power-mode.battery", "power-mode.adapter"]
            default: throw ValidationError("--source must be battery, adapter or all")
            }
            try await setKeys(keys.map { ($0, mode) }, json: output.json)
        }
    }
}

// MARK: - apps (F20)

struct AppsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "apps", abstract: "Apps using significant energy.")
    @OptionGroup var output: OutputOptions
    @Option(help: "low, medium or high (default: the apps.threshold setting)") var threshold: String?
    @Flag(name: .long, help: "Include background processes.") var includeBackground = false

    func run() async throws {
        var t: AppsThreshold?
        if let threshold {
            guard let v = AppsThreshold(rawValue: threshold) else { throw ValidationError("--threshold must be low, medium or high") }
            t = v
        }
        let request = DaemonRequest.apps(threshold: t, includeBackground: includeBackground ? true : nil)
        guard case .apps(let apps) = try await CLI.send(request, json: output.json) else { return }
        if output.json { try CLI.printJSON(apps); return }
        if apps.isEmpty { CLI.ctx.stdout("no apps above the threshold"); return }
        let width = min(40, apps.map(\.name.count).max() ?? 10)
        for a in apps {
            let name = a.name.count > width ? String(a.name.prefix(width - 1)) + "…" : a.name.padding(toLength: width, withPad: " ", startingAt: 0)
            CLI.ctx.stdout("\(name)  \(String(format: "%6.1f", a.energyImpact))  pid \(a.pid)\(a.isBackground ? "  (background)" : "")")
        }
    }
}

// MARK: - power (F21 numbers)

struct PowerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "power", abstract: "Power flow: adapter → battery → Mac, in watts.")
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let s = try await CLI.status(json: output.json)
        struct Body: Encodable { let adapterConnected: Bool; let adapterInW: Double?; let batteryW: Double?; let systemLoadW: Double?; let flow: String }
        let p = s.power
        let flow = PowerFlowText.describe(p, adapterConnected: s.adapter.connected)
        if output.json {
            try CLI.printJSON(Body(adapterConnected: s.adapter.connected, adapterInW: p?.adapterInW, batteryW: p?.batteryW, systemLoadW: p?.systemLoadW, flow: flow))
            return
        }
        guard let p else { CLI.ctx.stdout("power telemetry is not available on this Mac"); return }
        CLI.ctx.stdout(String(format: "adapter in   %6.1f W", p.adapterInW))
        CLI.ctx.stdout(String(format: "battery      %+6.1f W  (%@)", p.batteryW, p.batteryW >= 0 ? "charging" : "supplying the Mac"))
        CLI.ctx.stdout(String(format: "system load  %6.1f W", p.systemLoadW))
        CLI.ctx.stdout(flow)
    }
}

enum PowerFlowText {
    /// One-line description of the four power-flow states (F21); flows under 1 W are ignored.
    static func describe(_ p: PowerFlow?, adapterConnected: Bool) -> String {
        guard let p else { return "unknown" }
        let charging = p.batteryW >= 1, supplying = p.batteryW <= -1
        switch (adapterConnected, charging, supplying) {
        case (false, _, _): return "battery → Mac"
        case (true, true, _): return "adapter → Mac + battery"
        case (true, _, true): return "adapter + battery → Mac"
        default: return "adapter → Mac (battery idle)"
        }
    }
}

// MARK: - led (F10)

struct LEDCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "led", abstract: "MagSafe LED.", subcommands: [Get.self, Set.self], defaultSubcommand: Get.self)

    struct Get: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            let s = try await CLI.status(json: output.json)
            struct Body: Encodable { let led: LEDColor }
            if output.json { try CLI.printJSON(Body(led: s.led)) } else { CLI.ctx.stdout(s.led == .system ? "auto" : s.led.rawValue) }
        }
    }

    struct Set: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Argument(help: "auto, green, orange, orange-blink or off") var color: String
        func run() async throws {
            let value: LEDColor?
            switch color {
            case "auto": value = nil
            case "green": value = .green
            case "orange": value = .orange
            case "orange-blink": value = .orangeBlink
            case "off": value = .off
            default: throw ValidationError("color must be auto, green, orange, orange-blink or off")
            }
            try CLI.printMessage(try await CLI.send(.setLED(value), json: output.json), json: output.json)
        }
    }
}

// MARK: - health

struct HealthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "health", abstract: "Battery health: capacity, cycles, condition, temperature.")
    @OptionGroup var output: OutputOptions

    struct Body: Encodable, Equatable {
        let maxCapacityPct: Int?, cycles: Int?, condition: String
        let designCapacitymAh: Int?, fullChargeCapacitymAh: Int?
        let temperatureC: Double?, voltageV: Double?
    }

    static func body(_ s: StatusSnapshot) -> Body {
        // macOS reports "Service Recommended" below 80% of design capacity.
        let condition = s.health.condition ?? "unknown"
        return Body(maxCapacityPct: s.health.maxCapacityPct, cycles: s.health.cycles, condition: condition,
                    designCapacitymAh: s.designCapacitymAh, fullChargeCapacitymAh: s.fullChargeCapacitymAh,
                    temperatureC: s.battery.temperatureC, voltageV: s.battery.voltageV)
    }

    func run() async throws {
        let b = Self.body(try await CLI.status(json: output.json))
        if output.json { try CLI.printJSON(b); return }
        CLI.ctx.stdout("condition      \(b.condition)")
        if let m = b.maxCapacityPct { CLI.ctx.stdout("max capacity   \(m)%") }
        if let c = b.cycles { CLI.ctx.stdout("cycles         \(c)") }
        if let d = b.designCapacitymAh { CLI.ctx.stdout("design         \(d) mAh") }
        if let f = b.fullChargeCapacitymAh { CLI.ctx.stdout("full charge    \(f) mAh") }
        if let t = b.temperatureC { CLI.ctx.stdout(String(format: "temperature    %.1f °C", t)) }
        if let v = b.voltageV { CLI.ctx.stdout(String(format: "voltage        %.2f V", v)) }
    }
}

// MARK: - history

struct HistoryCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "history", abstract: "Recorded battery history (kept 90 days).")
    @OptionGroup var output: OutputOptions
    @Option(help: "level, temp, power, system-load, adapter-power, capacity or cycles") var metric = "level"
    @Option(help: "How far back, e.g. 1h, 24h, 7d.") var since = "24h"
    @Option(help: "Maximum number of points (averaged).") var points = 200
    @Flag(name: .long, help: "Print CSV.") var csv = false

    static func metric(_ name: String) -> HistoryMetric? {
        switch name {
        case "level": .level
        case "temp", "temperature": .temperature
        case "power": .power
        case "system-load", "load": .systemLoad
        case "adapter-power", "adapter": .adapterPower
        case "capacity": .capacity
        case "cycles": .cycles
        default: nil
        }
    }

    static func csv(_ series: HistorySeries) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        var lines = ["time,\(series.metric.rawValue)"]
        for p in series.points {
            let v = p.value.rounded() == p.value ? String(Int(p.value)) : String(format: "%.2f", p.value)
            lines.append("\(f.string(from: p.date)),\(v)")
        }
        return lines.joined(separator: "\n")
    }

    func run() async throws {
        guard let m = Self.metric(metric) else { throw ValidationError("unknown metric '\(metric)'") }
        guard case .some(.some(let seconds)) = CLI.parseDuration(since) else { throw ValidationError("invalid --since '\(since)'; use e.g. 1h, 24h or 7d") }
        guard (2...5000).contains(points) else { throw ValidationError("--points must be 2–5000") }
        guard case .history(let series) = try await CLI.send(.history(metric: m, sinceSeconds: seconds, maxPoints: points), json: output.json) else { return }
        if output.json { try CLI.printJSON(series); return }
        if csv { CLI.ctx.stdout(Self.csv(series)); return }
        guard !series.points.isEmpty else { CLI.ctx.stdout("no data recorded for this period yet"); return }
        let values = series.points.map(\.value)
        let lo = values.min()!, hi = values.max()!, avg = values.reduce(0, +) / Double(values.count)
        CLI.ctx.stdout(String(format: "%@ over %@: min %.1f · avg %.1f · max %.1f · latest %.1f (%d points)",
                              m.rawValue, since, lo, avg, hi, values.last!, values.count))
        CLI.ctx.stdout(Self.sparkline(values))
    }

    static func sparkline(_ values: [Double], width: Int = 60) -> String {
        guard !values.isEmpty else { return "" }
        let bars = Array("▁▂▃▄▅▆▇█")
        let step = max(1, values.count / width)
        let sampled = stride(from: 0, to: values.count, by: step).map { values[$0] }
        let lo = sampled.min()!, hi = sampled.max()!
        return String(sampled.map { hi > lo ? bars[Int(($0 - lo) / (hi - lo) * Double(bars.count - 1))] : bars[0] })
    }
}

// MARK: - debug-report

struct DebugReport: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "debug-report",
        abstract: "Write a redacted diagnostics archive (no names, paths, addresses or serials). Review it before sharing.")
    @Option(name: .shortAndLong, help: "Output .zip path.") var output: String?

    func run() async throws {
        let client = CLI.ctx.makeClient()
        var files: [String: String] = [:]
        let enc = VChargeJSON.encoder(pretty: true)
        func add<T: Encodable>(_ name: String, _ value: T) { files[name] = (try? enc.encode(value)).map { String(decoding: $0, as: UTF8.self) } }

        files["version.txt"] = "vcharge \(BuildIdentity.version) (schema \(BuildIdentity.schemaVersion))\n" + Self.systemSummary()
        if case .status(let s)? = try? await client.send(.status) { add("status.json", s) } else { files["status.json"] = "daemon unreachable" }
        if case .config(let c)? = try? await client.send(.configList) { add("config.json", c.filter { !$0.key.hasPrefix("security.") }) }
        if case .events(let e)? = try? await client.send(.events(limit: 500)) {
            add("events.json", e.map(Redactor.event))
        }
        if case .diagnostics(let d)? = try? await client.send(.diagnostics) { add("diagnostics.json", d) }
        if case .powerMode(let p)? = try? await client.send(.powerMode) { add("power-mode.json", p) }

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("vibecharge-debug-\(UUID().uuidString)")
        let root = dir.appendingPathComponent("vibecharge-debug")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for (name, text) in files { try Redactor.redact(text).write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }

        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let out = URL(fileURLWithPath: output ?? "vibecharge-debug-\(stamp).zip")
        try? fm.removeItem(at: out)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", root.path, out.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { try CLI.fail(DaemonFailure(.failure, "could not write \(out.path)"), json: false) }
        CLI.ctx.stdout("wrote \(out.path) (\(files.keys.sorted().joined(separator: ", ")))")
        CLI.ctx.stdout("Personal data was redacted, but please review the archive before sharing it.")
    }

    static func systemSummary() -> String {
        var model = [CChar](repeating: 0, count: 64), size = model.count
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(String(decoding: model.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self))\n"
    }
}

/// Removes personal data from diagnostics (PID §14.3).
enum Redactor {
    /// Drops who/where, and the whole detail of events about access control or API tokens
    /// (allowed user names, token names).
    static func event(_ e: EventRecord) -> EventRecord {
        var r = e
        r.uid = nil; r.userName = nil; r.sshClient = nil
        let sensitive = r.detail.contains("security.") || r.detail.lowercased().contains("token") || r.kind.lowercased().contains("token")
        if sensitive { r.detail = "<redacted>" }
        return r
    }

    static func redact(_ text: String, home: String = NSHomeDirectory(), user: String = NSUserName(),
                       host: String = ProcessInfo.processInfo.hostName) -> String {
        var t = text
        if home.count > 1 { t = t.replacingOccurrences(of: home, with: "~") }
        let shortHost = host.split(separator: ".").first.map(String.init) ?? host
        for h in [host, shortHost] where h.count > 2 && h != "localhost" { t = t.replacingOccurrences(of: h, with: "<host>") }
        if user.count > 2 { t = t.replacingOccurrences(of: "/Users/\(user)", with: "~").replacingOccurrences(of: user, with: "<user>") }
        let patterns = [
            (#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, "<ip>"),                                                    // IPv4
            (#"\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b"#, "<ip>"),                                // IPv6
            (#"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#, "<uuid>"),
            (#"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, "<email>"),
            (#"/Users/[^/\s"]+"#, "~"),
        ]
        for (pattern, replacement) in patterns {
            t = t.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return t
    }
}

// MARK: - api (PID §6.8)

struct APICommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "api", abstract: "Local HTTP API (off by default).",
                                                    subcommands: [Status.self, Enable.self, Disable.self, Token.self, Cert.self], defaultSubcommand: Status.self)

    struct Status: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            guard case .config(let all) = try await CLI.send(.configList, json: output.json) else { return }
            let api = all.filter { $0.key.hasPrefix("api.") }
            if output.json { try CLI.printJSON(api); return }
            for e in api { CLI.ctx.stdout("\(e.key) = \(e.value.text)") }
        }
    }

    struct Enable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Enable the API. Binding to 0.0.0.0 requires TLS (generated automatically).")
        @OptionGroup var output: OutputOptions
        @Option(help: "127.0.0.1 (default) or 0.0.0.0") var bind: String?
        @Option(help: "TCP port (default 8737)") var port: Int?
        func run() async throws {
            var pairs: [(String, String)] = []
            if let bind {
                guard APIBind(rawValue: bind) != nil else { throw ValidationError("--bind must be 127.0.0.1 or 0.0.0.0") }
                pairs.append(("api.bind", bind))
            }
            if let port { pairs.append(("api.port", String(port))) }
            pairs.append(("api.enabled", "on"))
            try await setKeys(pairs, json: output.json)
        }
    }

    struct Disable: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try await setKeys([("api.enabled", "off")], json: output.json) }
    }

    struct Token: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Bearer tokens for the API.", subcommands: [Create.self, List.self, Revoke.self], defaultSubcommand: List.self)

        struct Create: AsyncParsableCommand {
            @OptionGroup var output: OutputOptions
            @Option(help: "A name for the client, e.g. homeassistant.") var name: String
            @Flag(name: .long, help: "Allow GET requests only.") var readOnly = false
            func run() async throws {
                guard name.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
                    throw ValidationError("--name may contain letters, digits, '.', '_' and '-' (max 64)")
                }
                guard case .apiTokenCreated(let n, let token) = try await CLI.send(.apiTokenCreate(name: name, readOnly: readOnly), json: output.json) else { return }
                if output.json {
                    struct Body: Encodable { let name: String; let token: String; let readOnly: Bool }
                    try CLI.printJSON(Body(name: n, token: token, readOnly: readOnly))
                } else {
                    CLI.ctx.stdout(token)
                    CLI.ctx.stderr("token '\(n)' created\(readOnly ? " (read-only)" : ""). It is shown only once; store it securely.")
                }
            }
        }

        struct List: AsyncParsableCommand {
            @OptionGroup var output: OutputOptions
            func run() async throws {
                guard case .apiTokens(let tokens) = try await CLI.send(.apiTokenList, json: output.json) else { return }
                if output.json { try CLI.printJSON(tokens); return }
                if tokens.isEmpty { CLI.ctx.stdout("no tokens"); return }
                let f = ISO8601DateFormatter()
                for t in tokens {
                    CLI.ctx.stdout("\(t.name)\(t.readOnly ? " (read-only)" : "")  created \(f.string(from: t.created))" + (t.lastUsed.map { "  last used \(f.string(from: $0))" } ?? ""))
                }
            }
        }

        struct Revoke: AsyncParsableCommand {
            @OptionGroup var output: OutputOptions
            @Argument var name: String
            func run() async throws { try CLI.printMessage(try await CLI.send(.apiTokenRevoke(name: name), json: output.json), json: output.json) }
        }
    }

    struct Cert: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the TLS certificate fingerprint (for pinning).")
        @OptionGroup var output: OutputOptions
        func run() async throws {
            guard case .apiCertificate(let fp) = try await CLI.send(.apiCertificate, json: output.json) else { return }
            if output.json { struct Body: Encodable { let sha256: String? }; try CLI.printJSON(Body(sha256: fp)) }
            else { CLI.ctx.stdout(fp.map { "SHA-256 \($0)" } ?? "no certificate yet (created when the API is bound to 0.0.0.0)") }
        }
    }
}

// MARK: - daemon lifecycle

struct DaemonCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "daemon", abstract: "The VibeCharge background service.",
                                                    subcommands: [Status.self, Restart.self, Writes.self, ResetHardware.self, Install.self, Uninstall.self],
                                                    defaultSubcommand: Status.self)

    static func kickstart() throws {
        let target = "system/\(BuildIdentity.machServiceName)"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "-k", target]
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0 { try CLI.fail(DaemonFailure(.failure, "launchctl kickstart \(target) failed (\(p.terminationStatus))"), json: false) }
    }

    struct Writes: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Allow or forbid hardware control by the daemon (root). Restarts the daemon.",
            discussion: "Without this, the daemon is read-only. Equivalent to starting vchargd with --enable-writes.")
        @Argument(help: "enable, disable or status") var action: String = "status"
        func run() async throws {
            let marker = DaemonPaths.writesEnabledMarker
            switch action {
            case "status":
                CLI.ctx.stdout(DaemonPaths.writesEnabledByMarker() ? "hardware writes: enabled (marker file)" : "hardware writes: not enabled by marker (the daemon may still use --enable-writes)")
                return
            case "enable", "disable": break
            default: throw ValidationError("use enable, disable or status")
            }
            guard geteuid() == 0 else {
                try CLI.fail(DaemonFailure(.permissionDenied, "this needs root: sudo vcharge daemon writes \(action)"), json: false)
            }
            let fm = FileManager.default
            if action == "enable" {
                try fm.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: marker.path, contents: Data("enabled by vcharge\n".utf8), attributes: [.posixPermissions: 0o644])
            } else {
                try? fm.removeItem(at: marker)
            }
            try DaemonCommand.kickstart()
            CLI.ctx.stdout("hardware writes \(action)d; daemon restarted")
        }
    }

    struct ResetHardware: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "reset-hardware",
            abstract: "Restore charging and undo persistent hardware changes (used before uninstalling).")
        @OptionGroup var output: OutputOptions
        func run() async throws { try CLI.printMessage(try await CLI.send(.resetHardware, json: output.json), json: output.json) }
    }

    struct Status: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            guard case .diagnostics(let d) = try await CLI.send(.diagnostics, json: output.json) else { return }
            if output.json { try CLI.printJSON(d); return }
            for k in d.keys.sorted() { CLI.ctx.stdout("\(k): \(d[k]!)") }
        }
    }

    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Restart the daemon (root). Charging is restored while it restarts.")
        func run() async throws {
            guard geteuid() == 0 else {
                try CLI.fail(DaemonFailure(.permissionDenied, "restarting the daemon needs root: sudo vcharge daemon restart"), json: false)
            }
            try DaemonCommand.kickstart()
            CLI.ctx.stdout("restarted system/\(BuildIdentity.machServiceName)")
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "How to install the daemon.")
        func run() async throws {
            CLI.ctx.stdout("""
            Install with the package (works over SSH):
              sudo installer -pkg VibeCharge.pkg -target /
            or open VibeCharge.app once and approve it in System Settings → General → Login Items.
            See docs/install.md.
            """)
        }
    }

    struct Uninstall: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove VibeCharge (restores charging first).")
        @Flag(name: .long) var keepSettings = false
        func run() async throws {
            let script = "/Applications/VibeCharge.app/Contents/Resources/uninstall.sh"
            guard FileManager.default.isExecutableFile(atPath: script) else {
                try CLI.fail(DaemonFailure(.failure, "uninstaller not found at \(script); see docs/install.md"), json: false)
            }
            guard geteuid() == 0 else {
                try CLI.fail(DaemonFailure(.permissionDenied, "uninstalling needs root: sudo vcharge daemon uninstall"), json: false)
            }
            // We are root: never run a script that a non-admin user could have replaced (e.g. a drag-installed app).
            guard let trusted = DaemonPaths.pathSafeToExecuteAsRoot(URL(fileURLWithPath: script)) else {
                try CLI.fail(DaemonFailure(.permissionDenied,
                    "refusing to run \(script) as root: it and its folders must be owned by root and not writable by "
                    + "other users. Reinstall with the package, or review the script and run it yourself with sudo."), json: false)
            }
            let p = Process()
            p.executableURL = trusted // the checked canonical path, not the original one
            p.arguments = keepSettings ? ["--keep-settings"] : []
            try p.run(); p.waitUntilExit()
            throw ExitCode(p.terminationStatus)
        }
    }
}
