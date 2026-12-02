import ArgumentParser
import Foundation
import VibeChargeCore

public struct VCharge: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "vcharge",
        abstract: "Check and control VibeCharge battery charging, locally or over SSH.",
        discussion: """
        Exit codes: 0 ok · 1 error · 2 usage · 3 daemon unreachable · 4 permission denied · \
        5 unsupported on this Mac · 6 precondition failed · 7 locked (macOS calibration)

        Remote: 'vcharge --host <ssh-alias> <command>' runs the command on another Mac over SSH.
        """,
        version: BuildIdentity.version,
        subcommands: [
            Status.self, State.self, Limit.self, Pause.self, Resume.self, Discharge.self, TopUp.self,
            Calibrate.self, Sailing.self, Heat.self, Sleep.self, LEDCommand.self, PowerModeCommand.self, AppsCommand.self,
            PowerCommand.self, HealthCommand.self, ScheduleCommand.self, HistoryCommand.self, Config.self, Log.self,
            Doctor.self, DebugReport.self, APICommand.self, DaemonCommand.self, Version.self,
        ]
    )
    public init() {}
}

// MARK: - status / state

struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show battery, adapter, charge-control and daemon status.")
    @OptionGroup var output: OutputOptions
    @Option(name: .long, help: ArgumentHelp("Refresh every N seconds until interrupted.", valueName: "seconds"))
    var watch: Int?

    func run() async throws {
        repeat {
            let s = try await CLI.status(json: output.json)
            if output.json { try CLI.printJSON(s) } else { CLI.ctx.stdout(StatusRenderer.render(s, color: CLI.ctx.isTTY)) }
            if let w = watch { try await Task.sleep(for: .seconds(max(1, w))) }
        } while watch != nil && !Task.isCancelled
    }
}

struct State: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print only the state (charging, pause, sailing, discharging, …).")
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let s = try await CLI.status(json: output.json)
        if output.json {
            struct Body: Encodable { let schema: Int; let state: ChargeState }
            try CLI.printJSON(Body(schema: s.schema, state: s.state))
        } else {
            CLI.ctx.stdout(s.state.rawValue)
        }
    }
}

// MARK: - limit

struct Limit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Get or set the charge limit.", subcommands: [Get.self, Set.self], defaultSubcommand: Get.self)

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the charge limit.")
        @OptionGroup var output: OutputOptions
        func run() async throws {
            guard case .value(let e) = try await CLI.send(.configGet(key: "limit"), json: output.json) else { return }
            if output.json { try CLI.printJSON(e) } else { CLI.ctx.stdout(e.value.text) }
        }
    }

    struct Set: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Set the charge limit in percent.")
        @OptionGroup var output: OutputOptions
        @Argument(help: "Limit in percent (20–100; on the native macOS limit: 80, 85, 90, 95 or 100).") var percent: Int
        func run() async throws {
            guard case .value(let e) = try await CLI.send(.setLimit(percent), json: output.json) else { return }
            if output.json { try CLI.printJSON(e) } else { CLI.ctx.stdout("charge limit set to \(e.value.text)%") }
        }
    }
}

// MARK: - simple actions

struct Pause: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Pause charging at the current level (limit := current %).")
    @OptionGroup var output: OutputOptions
    func run() async throws { try CLI.printMessage(try await CLI.send(.pause, json: output.json), json: output.json) }
}

struct Resume: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Restore the limit that was active before 'vcharge pause'.")
    @OptionGroup var output: OutputOptions
    func run() async throws { try CLI.printMessage(try await CLI.send(.resume, json: output.json), json: output.json) }
}

struct Discharge: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Discharge to the charge limit while plugged in.", subcommands: [Start.self, Stop.self], defaultSubcommand: Start.self)

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start discharging (optionally setting a new limit first).")
        @OptionGroup var output: OutputOptions
        @Option(name: .long, help: "Set the limit to this value, then discharge to it.") var to: Int?
        func run() async throws { try CLI.printMessage(try await CLI.send(.discharge(to: to), json: output.json), json: output.json) }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop discharging.")
        @OptionGroup var output: OutputOptions
        func run() async throws { try CLI.printMessage(try await CLI.send(.stopDischarge, json: output.json), json: output.json) }
    }
}

struct TopUp: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "topup", abstract: "Charge to 100% once (ends when unplugged).",
                                                    subcommands: [Start.self, Stop.self], defaultSubcommand: Start.self)
    struct Start: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try CLI.printMessage(try await CLI.send(.topUp(start: true), json: output.json), json: output.json) }
    }
    struct Stop: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try CLI.printMessage(try await CLI.send(.topUp(start: false), json: output.json), json: output.json) }
    }
}

struct Calibrate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Calibration mode: charge to 100%, discharge to 10%, charge to 100%, return to the limit.",
                                                    subcommands: [Start.self, Stop.self, CalStatus.self], defaultSubcommand: CalStatus.self)
    struct Start: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try CLI.printMessage(try await CLI.send(.calibrate(start: true), json: output.json), json: output.json) }
    }
    struct Stop: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try CLI.printMessage(try await CLI.send(.calibrate(start: false), json: output.json), json: output.json) }
    }
    struct CalStatus: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "status", abstract: "Show calibration progress.")
        @OptionGroup var output: OutputOptions
        func run() async throws {
            let s = try await CLI.status(json: output.json)
            struct Body: Encodable { let active: Bool; let phase: CalibrationPhase?; let macosCalibration: Bool }
            let body = Body(active: s.calibrationPhase != nil, phase: s.calibrationPhase, macosCalibration: s.macosCalibration.active)
            if output.json { try CLI.printJSON(body) }
            else if s.macosCalibration.active { CLI.ctx.stdout("macOS is forcing a battery calibration (VibeCharge calibration is locked)") }
            else { CLI.ctx.stdout(s.calibrationPhase.map { "calibrating: \($0.rawValue)" } ?? "not calibrating") }
        }
    }
}

// MARK: - feature shortcuts over config keys

/// `vcharge sailing enable --interval 10` is sugar for config keys, so every path stays in one catalogue.
func setKeys(_ pairs: [(String, String)], json: Bool) async throws {
    var last: ConfigEntry?
    for (k, v) in pairs {
        if case .value(let e) = try await CLI.send(.configSet(key: k, value: v), json: json) { last = e }
    }
    if json, let last { try CLI.printJSON(last) } else { CLI.ctx.stdout(pairs.map { "\($0.0) = \($0.1)" }.joined(separator: "\n")) }
}

func printKeys(_ keys: [String], json: Bool) async throws {
    var entries: [ConfigEntry] = []
    for k in keys { if case .value(let e) = try await CLI.send(.configGet(key: k), json: json) { entries.append(e) } }
    if json { try CLI.printJSON(Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.value) })) }
    else { for e in entries { CLI.ctx.stdout("\(e.key) = \(e.value.text)") } }
}

struct Sailing: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Sailing mode: don't recharge until the level drops below limit − interval.",
                                                    subcommands: [Get.self, Enable.self, Disable.self], defaultSubcommand: Get.self)
    struct Get: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try await printKeys(["sailing.enabled", "sailing.interval"], json: output.json) }
    }
    struct Enable: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Option(help: "Interval in percent (1–20).") var interval: Int?
        func run() async throws {
            var pairs = [("sailing.enabled", "on")]
            if let interval { pairs.insert(("sailing.interval", String(interval)), at: 0) }
            try await setKeys(pairs, json: output.json)
        }
    }
    struct Disable: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try await setKeys([("sailing.enabled", "off")], json: output.json) }
    }
}

struct Heat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Heat protection: pause charging above a battery temperature.",
                                                    subcommands: [Get.self, Enable.self, Disable.self], defaultSubcommand: Get.self)
    struct Get: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try await printKeys(["heat.enabled", "heat.max-temp"], json: output.json) }
    }
    struct Enable: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Option(name: .customLong("max-temp"), help: "Maximum temperature in °C (25–50).") var maxTemp: Int?
        func run() async throws {
            var pairs = [("heat.enabled", "on")]
            if let maxTemp { pairs.insert(("heat.max-temp", String(maxTemp)), at: 0) }
            try await setKeys(pairs, json: output.json)
        }
    }
    struct Disable: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try await setKeys([("heat.enabled", "off")], json: output.json) }
    }
}

struct Sleep: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Sleep control: keep the Mac awake for a while.",
                                                    subcommands: [Prevent.self, Stop.self, SleepStatus.self], defaultSubcommand: SleepStatus.self)
    struct SleepStatus: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "status", abstract: "Show whether sleep is being prevented.")
        @OptionGroup var output: OutputOptions
        func run() async throws {
            let s = try await CLI.status(json: output.json)
            if output.json { try CLI.printJSON(s.sleep); return }
            if !s.sleep.prevented { CLI.ctx.stdout("sleep allowed"); return }
            if s.sleep.indefinitely { CLI.ctx.stdout("sleep prevented indefinitely"); return }
            if let until = s.sleep.preventedUntil {
                let left = max(0, Int(until.timeIntervalSinceNow))
                CLI.ctx.stdout("sleep prevented for another \(left / 3600)h \((left % 3600) / 60)m")
            } else {
                CLI.ctx.stdout("sleep prevented (by a VibeCharge rule, e.g. until the limit is reached)")
            }
        }
    }
    struct Prevent: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Prevent sleep, e.g. 30m, 1h, 3h, 1h30m or forever.")
        @OptionGroup var output: OutputOptions
        @Argument var duration: String = "forever"
        func run() async throws {
            guard let seconds = CLI.parseDuration(duration) else {
                throw ValidationError("invalid duration '\(duration)'; use e.g. 30m, 1h, 3h, 1h30m or forever")
            }
            try CLI.printMessage(try await CLI.send(.preventSleep(seconds: seconds), json: output.json), json: output.json)
        }
    }
    struct Stop: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws { try CLI.printMessage(try await CLI.send(.allowSleep, json: output.json), json: output.json) }
    }
}

// MARK: - config

struct Config: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List, read and change every setting (same keys as the app).",
                                                    subcommands: [List.self, Get.self, Set.self, Reset.self, Export.self, Import.self])

    struct List: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            guard case .config(let entries) = try await CLI.send(.configList, json: output.json) else { return }
            if output.json { try CLI.printJSON(entries); return }
            let width = entries.map(\.key.count).max() ?? 10
            for e in entries {
                let changed = e.value != e.defaultValue ? " *" : ""
                CLI.ctx.stdout("\(e.key.padding(toLength: width, withPad: " ", startingAt: 0))  \(e.value.text)\(changed)")
            }
        }
    }

    struct Get: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Argument var key: String
        func run() async throws {
            guard case .value(let e) = try await CLI.send(.configGet(key: key), json: output.json) else { return }
            if output.json { try CLI.printJSON(e) } else { CLI.ctx.stdout(e.value.text) }
        }
    }

    struct Set: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Argument var key: String
        @Argument var value: String
        func run() async throws {
            guard case .value(let e) = try await CLI.send(.configSet(key: key, value: value), json: output.json) else { return }
            if output.json { try CLI.printJSON(e) } else { CLI.ctx.stdout("\(e.key) = \(e.value.text)") }
        }
    }

    struct Reset: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Argument(help: "Key to reset; omit to reset everything.") var key: String?
        func run() async throws { try CLI.printMessage(try await CLI.send(.configReset(key: key), json: output.json), json: output.json) }
    }

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print settings as JSON (security.* omitted unless --include-security).")
        @Flag(name: .long) var includeSecurity = false
        func run() async throws {
            guard case .config(let entries) = try await CLI.send(.configList, json: true) else { return }
            let dict = Dictionary(uniqueKeysWithValues: entries
                .filter { includeSecurity || !$0.key.hasPrefix("security.") }
                .map { ($0.key, $0.value) })
            CLI.ctx.stdout(String(decoding: try VChargeJSON.encoder(pretty: true).encode(dict), as: UTF8.self))
        }
    }

    struct Import: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Argument(help: "JSON file produced by 'vcharge config export', or - for stdin.") var file: String
        @Flag(name: .long) var dryRun = false
        func run() async throws {
            let data = file == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: URL(fileURLWithPath: file))
            let values: [String: SettingValue]
            do { values = try VChargeJSON.decoder().decode([String: SettingValue].self, from: data) }
            catch { throw ValidationError("'\(file)' is not a settings JSON object: \(error.localizedDescription)") }
            try CLI.printMessage(try await CLI.send(.configImport(settings: values, dryRun: dryRun), json: output.json), json: output.json)
        }
    }
}

// MARK: - log / doctor / version

struct Log: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show recent daemon events (commands, state changes, fail-safes).")
    @OptionGroup var output: OutputOptions
    @Option(name: .shortAndLong) var limit = 50
    @Option(help: "Only events newer than this, e.g. 30m, 1h, 2d.") var since: String?
    @Flag(name: .shortAndLong, help: "Keep printing new events until interrupted.") var follow = false

    func run() async throws {
        var cutoff = Date.distantPast
        if let since {
            guard case .some(.some(let seconds)) = CLI.parseDuration(since) else { throw ValidationError("invalid --since '\(since)'") }
            cutoff = Date().addingTimeInterval(-TimeInterval(seconds))
        }
        let f = ISO8601DateFormatter()
        var seen = cutoff
        repeat {
            guard case .events(let all) = try await CLI.send(.events(limit: follow ? 500 : limit), json: output.json) else { return }
            let events = all.filter { $0.date > seen }
            if let last = events.last?.date { seen = last }
            if output.json {
                if follow { for e in events { CLI.ctx.stdout(String(decoding: try VChargeJSON.encoder().encode(e), as: UTF8.self)) } }
                else { try CLI.printJSON(events) }
            } else {
                for e in events {
                    let who = (e.userName.map { " user=\($0)" } ?? "") + (e.uid.map { " uid=\($0)" } ?? "")
                    let from = e.sshClient.map { " from=\($0)" } ?? ""
                    CLI.ctx.stdout("\(f.string(from: e.date))  \(e.kind)\(who)\(from)  \(e.detail)")
                }
            }
            if follow { try await Task.sleep(for: .seconds(2)) }
        } while follow && !Task.isCancelled
    }
}

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check the daemon, hardware support and common conflicts.")
    @OptionGroup var output: OutputOptions

    func run() async throws {
        struct Check: Encodable { let name: String; let ok: Bool; let detail: String }
        var checks: [Check] = []
        var status: StatusSnapshot?
        do {
            if case .status(let s) = try await CLI.ctx.makeClient().send(.status) { status = s }
            checks.append(Check(name: "daemon", ok: status != nil, detail: status.map { "running (v\($0.daemon.version), backend \($0.daemon.backend))" } ?? "unexpected response"))
        } catch {
            checks.append(Check(name: "daemon", ok: false, detail: "\(error)"))
        }
        if let s = status {
            checks.append(Check(name: "control", ok: s.daemon.writesEnabled, detail: s.daemon.writesEnabled ? "charging control enabled" : "read-only (no charging control on this Mac yet)"))
            checks.append(Check(name: "macos-calibration", ok: !s.macosCalibration.active, detail: s.macosCalibration.active ? "macOS is forcing a full charge; limits are ignored until it finishes" : "not active"))
            for w in s.warnings { checks.append(Check(name: "warning", ok: false, detail: w)) }
        }
        let env = ProcessInfo.processInfo.environment
        if env["SSH_CONNECTION"] != nil, !(env["PATH"] ?? "").split(separator: ":").contains("/usr/local/bin") {
            checks.append(Check(name: "ssh-path", ok: false, detail: "/usr/local/bin is not in PATH for SSH commands; use the full path or add it to ~/.zshenv"))
        }
        if output.json { try CLI.printJSON(checks) }
        else { for c in checks { CLI.ctx.stdout("\(c.ok ? "✓" : "✗") \(c.name): \(c.detail)") } }
        if checks.contains(where: { $0.name == "daemon" && !$0.ok }) { throw ExitCode(VChargeExitCode.daemonUnreachable.rawValue) }
    }
}

struct Version: AsyncParsableCommand {
    @OptionGroup var output: OutputOptions
    func run() async throws {
        struct Body: Encodable { let version: String; let schema: Int }
        let body = Body(version: BuildIdentity.version, schema: BuildIdentity.schemaVersion)
        if output.json { try CLI.printJSON(body) } else { CLI.ctx.stdout("vcharge \(body.version) (schema \(body.schema))") }
    }
}
