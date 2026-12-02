// vchargd — VibeCharge daemon (PID §7.1).
//
// Usage:
//   vchargd [--simulated] [--enable-writes] [--enable-smc-writes] [--config <path>] [--data-dir <dir>]
//           [--peer-requirement <req>] [--interval <s>]
//
// Production: installed as a root LaunchDaemon with a MachServices entry for BuildIdentity.machServiceName.
// Development: may run as a per-user LaunchAgent (see scripts/dev/dev-agent.sh); use --data-dir to keep its files
// out of /Library.
//
// Hardware control is opt-in:
//   --enable-writes (or the root-owned marker file, `sudo vcharge daemon writes enable`) allows the macOS native
//     charge limit, verified in spike E1.
//   --enable-smc-writes additionally allows SMC writes (adapter-disable/discharge, MagSafe LED, Intel BCLM). These
//     values come from other projects and are NOT yet verified on our reference hardware (spike E2/E3).
import Foundation
import VibeChargeCore
import VibeChargeDaemonKit
import VibeChargeHardware
import VibeChargeHistory
import VibeChargeHTTP
import VibeChargeSchedule
import VibeChargeSystem

func argValue(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
let flags = Set(CommandLine.arguments)
func log(_ s: String) { FileHandle.standardError.write(Data("vchargd: \(s)\n".utf8)) }

let isRoot = geteuid() == 0
let simulated = flags.contains("--simulated")
let dataDir = argValue("--data-dir").map { URL(fileURLWithPath: $0) } ?? DaemonPaths.supportDirectory
try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o755])

// MARK: Hardware backend

let writesEnabled = flags.contains("--enable-writes") || DaemonPaths.writesEnabledByMarker()
let smcWritesEnabled = writesEnabled && flags.contains("--enable-smc-writes")
let hardware: any ChargeHardware
if simulated {
    hardware = SimulatedHardware()
} else {
    hardware = HardwareFactory.make(writesEnabled: writesEnabled, smcWritesEnabled: smcWritesEnabled)
    if smcWritesEnabled { SMCWriteGate.enable() }
}
log("backend \(hardware.backendName), control \(hardware.canControl ? "ENABLED (\(hardware.enforces.names.joined(separator: ", ")))" : "disabled (read-only)")")
if smcWritesEnabled { log("WARNING: experimental SMC writes enabled (spike E2/E3 not verified)") }

// MARK: Services

let historyStore: any HistoryRecording
if simulated {
    historyStore = InMemoryHistoryStore()
} else if let sqlite = try? SQLiteHistoryStore(url: dataDir.appendingPathComponent("history.sqlite")) {
    historyStore = sqlite
} else {
    log("WARNING: cannot open the history database; keeping history in memory only")
    historyStore = InMemoryHistoryStore()
}

let tlsDir = dataDir.appendingPathComponent("tls")
let certPath = tlsDir.appendingPathComponent("api-cert.pem").path
let tokens: TokenStore? = {
    do {
        return try TokenStore(fileURL: dataDir.appendingPathComponent("api-tokens.json"),
                              certificateFingerprint: { TLSIdentityLoader.fingerprint(pemCertificateAt: certPath) })
    } catch {
        log("WARNING: cannot load API tokens: \(error)")
        return nil
    }
}()

let schedule = ScheduleEngine(store: FileScheduleStore(url: dataDir.appendingPathComponent("schedule.json")),
                              calendar: .autoupdatingCurrent)

let services = DaemonServices(
    history: historyStore,
    energy: ProcessEnergyMonitor(),
    powerModes: simulated ? nil : PMSetPowerModes(),
    sleep: simulated ? nil : IOKitSleepAssertions(),
    wake: (simulated || !isRoot) ? nil : IOKitWakeScheduler(), // wake timers need root
    apiTokens: tokens,
    schedule: schedule)

let configURL = argValue("--config").map { URL(fileURLWithPath: $0) } ?? dataDir.appendingPathComponent("config.json")
let service = DaemonService(hardware: hardware, store: FileSettingsStore(url: configURL), services: services)

// MARK: XPC

let requirement = argValue("--peer-requirement") ?? ProcessInfo.processInfo.environment["VCHARGE_PEER_REQUIREMENT"]
if requirement == nil { log("WARNING: no peer code-signing requirement set; any local process may connect (development only)") }
let listener = XPCDaemonListener(service: service, codeSigningRequirement: requirement)
listener.resume()
log("listening on \(BuildIdentity.machServiceName)")

// MARK: HTTP API (PID §6.8): started, stopped or rebound whenever api.* settings change

actor APIController {
    private var server: HTTPAPIServer?
    private var running: (bind: APIBind, port: Int)?

    func sync(_ s: Settings) async {
        let wanted = s.apiEnabled ? (s.apiBind, s.apiPort) : nil
        if let r = running, let w = wanted, r.bind == w.0, r.port == w.1 { return }
        if running == nil && wanted == nil { return }
        server?.stop(); server = nil; running = nil
        guard let (bind, port) = wanted, let tokens else { return }
        var tls: HTTPAPIConfiguration.TLSIdentitySource? = HTTPAPIConfiguration.TLSIdentitySource.fromEnvironment()
        if tls == nil && bind == .any { tls = Self.selfSignedIdentity() }
        let config = HTTPAPIConfiguration(bind: bind, port: UInt16(clamping: port), tls: tls)
        let http = HTTPAPIServer(configuration: config, tokens: tokens,
                                 handler: { request, caller in await service.handle(request, caller: caller) })
        do {
            try await http.start()
            server = http
            running = (bind, port)
            log("HTTP API listening on \(bind.rawValue):\(port)\(tls != nil ? " (TLS)" : "")")
        } catch {
            log("HTTP API not started: \(error)")
            running = (bind, port) // don't retry every tick; a settings change retries
        }
    }

    func stop() { server?.stop(); server = nil; running = nil }

    /// Loads, or creates on first use, the daemon's self-signed identity (`vcharge api cert` shows its fingerprint).
    static func selfSignedIdentity() -> HTTPAPIConfiguration.TLSIdentitySource? {
        let p12 = tlsDir.appendingPathComponent("api.p12"), pass = tlsDir.appendingPathComponent("api.p12.pass")
        let fm = FileManager.default
        if !fm.fileExists(atPath: p12.path) || !fm.fileExists(atPath: pass.path) {
            let candidates = [Bundle.main.resourceURL?.appendingPathComponent("make-tls-identity.sh"),
                              URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                                  .appendingPathComponent("../Resources/make-tls-identity.sh")]
            guard let found = candidates.compactMap({ $0?.standardizedFileURL }).first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
                log("cannot create a TLS identity: make-tls-identity.sh not found in the app bundle")
                return nil
            }
            // Running as root: never execute a script another user could have replaced (e.g. a drag-installed app).
            var script = found
            if isRoot {
                guard let trusted = DaemonPaths.pathSafeToExecuteAsRoot(found) else {
                    log("refusing to run \(found.lastPathComponent): it and its folders must be owned by root and not writable by others; "
                        + "install with the package, or set VCHARGE_API_TLS_P12 / VCHARGE_API_TLS_PASSPHRASE")
                    return nil
                }
                script = trusted // run the checked canonical path, not the original one
            }
            let host = ProcessInfo.processInfo.hostName.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [script.path, tlsDir.path, host.isEmpty ? "localhost" : host]
            p.standardOutput = FileHandle.nullDevice
            do { try p.run(); p.waitUntilExit() } catch { log("TLS identity generation failed: \(error)"); return nil }
            guard p.terminationStatus == 0 else { log("TLS identity generation failed (\(p.terminationStatus))"); return nil }
            log("created a self-signed TLS identity for the HTTP API")
        }
        guard let passphrase = try? String(contentsOf: pass, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return .init(pkcs12Path: p12.path, passphrase: passphrase)
    }
}
let api = APIController()

// MARK: Sleep/wake events (F11, schedules after wake)

if !simulated {
    let powerEvents = IOKitPowerEvents()
    Task {
        for await event in powerEvents.events() {
            switch event {
            case .willSleep:
                await service.tick(sleepImminent: true) // e.g. "stop charging when sleeping"
                await powerEvents.acknowledgeSleep()
            case .didWake:
                await service.tick() // also runs scheduled tasks missed while asleep
            default:
                break
            }
        }
    }
}

// MARK: Fail-safe on termination (PID §8.1)

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        log("received signal \(sig), restoring defaults")
        Task { await api.stop(); await service.shutdown(); exit(0) }
    }
    src.resume()
    signalSources.append(src)
}

// MARK: Control loop

let interval = Double(argValue("--interval") ?? "5") ?? 5
Task {
    while true {
        await service.tick()
        await api.sync(await service.currentSettings())
        try? await Task.sleep(for: .seconds(interval))
    }
}

dispatchMain()
