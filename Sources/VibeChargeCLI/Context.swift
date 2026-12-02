import ArgumentParser
import Foundation
import VibeChargeCore
import VibeChargeDaemonKit
import VibeChargeSchedule

/// Where output goes and how the daemon is reached. Swapped in tests via `CLIContext.$current`.
public struct CLIContext: Sendable {
    public var makeClient: @Sendable () -> any DaemonClient
    public var stdout: @Sendable (String) -> Void
    public var stderr: @Sendable (String) -> Void
    public var isTTY: Bool

    public init(makeClient: @escaping @Sendable () -> any DaemonClient,
                stdout: @escaping @Sendable (String) -> Void,
                stderr: @escaping @Sendable (String) -> Void,
                isTTY: Bool) {
        self.makeClient = makeClient; self.stdout = stdout; self.stderr = stderr; self.isTTY = isTTY
    }

    @TaskLocal public static var current: CLIContext = .live()

    /// Production context.
    /// - default: XPC to the system daemon.
    /// - `VCHARGE_XPC_USER=1`: XPC to a per-user agent (development).
    /// - `VCHARGE_SIMULATED=1`: in-process daemon with a simulated battery. Never touches real hardware.
    public static func live() -> CLIContext {
        let env = ProcessInfo.processInfo.environment
        let make: @Sendable () -> any DaemonClient
        if env["VCHARGE_SIMULATED"] == "1" {
            make = { SimulatedDaemon.shared.client }
        } else {
            let privileged = env["VCHARGE_XPC_USER"] != "1"
            make = { XPCDaemonClient(privileged: privileged) }
        }
        return CLIContext(makeClient: make,
                          stdout: { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) },
                          stderr: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
                          isTTY: isatty(STDOUT_FILENO) == 1)
    }
}

/// Process-local simulated daemon for `VCHARGE_SIMULATED=1`. Settings persist in the user's
/// Application Support folder so successive invocations behave consistently.
final class SimulatedDaemon: Sendable {
    static let shared = SimulatedDaemon()
    let client: InProcessClient

    private init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/VibeCharge")
        let schedule = ScheduleEngine(store: FileScheduleStore(url: dir.appendingPathComponent("simulated-schedule.json")),
                                      calendar: .autoupdatingCurrent)
        let service = DaemonService(hardware: SimulatedHardware(), store: FileSettingsStore(url: dir.appendingPathComponent("simulated-config.json")),
                                    services: DaemonServices(schedule: schedule))
        let caller = LocalAccounts.caller(uid: getuid(), sshClient: XPCDaemonClient.defaultMetadata()["sshClient"])
        client = InProcessClient(service: service, caller: caller)
    }
}

// MARK: - Shared options and helpers

struct OutputOptions: ParsableArguments {
    @Flag(name: .long, help: "Print machine-readable JSON (schema \(BuildIdentity.schemaVersion)).")
    var json = false
}

enum CLI {
    static var ctx: CLIContext { CLIContext.current }

    /// Sends a request and converts daemon failures into exit codes (PID §6.6).
    static func send(_ request: DaemonRequest, json: Bool) async throws -> DaemonResponse {
        let response: DaemonResponse
        do {
            response = try await ctx.makeClient().send(request)
        } catch let f as DaemonFailure {
            try fail(f, json: json)
        } catch {
            try fail(DaemonFailure(.daemonUnreachable, "cannot reach the VibeCharge daemon: \(error)"), json: json)
        }
        if case .failure(let f) = response { try fail(f, json: json) }
        return response
    }

    static func fail(_ f: DaemonFailure, json: Bool) throws -> Never {
        if json {
            struct ErrorBody: Encodable { let error: Inner; struct Inner: Encodable { let code: Int32; let name: String; let message: String } }
            let body = ErrorBody(error: .init(code: f.code.rawValue, name: "\(f.code)", message: f.message))
            ctx.stdout(String(decoding: (try? VChargeJSON.encoder().encode(body)) ?? Data(), as: UTF8.self))
        }
        ctx.stderr("vcharge: \(f.message)")
        throw ExitCode(f.code.rawValue)
    }

    static func printJSON<T: Encodable>(_ value: T) throws {
        ctx.stdout(String(decoding: try VChargeJSON.encoder(pretty: ctx.isTTY).encode(value), as: UTF8.self))
    }

    static func printMessage(_ response: DaemonResponse, json: Bool) throws {
        guard case .ok(let message) = response else { return }
        if json {
            struct OK: Encodable { let ok = true; let message: String? }
            try printJSON(OK(message: message))
        } else if let message {
            ctx.stdout(message)
        }
    }

    static func status(json: Bool) async throws -> StatusSnapshot {
        guard case .status(let s) = try await send(.status, json: json) else {
            try fail(DaemonFailure(.failure, "unexpected response from daemon"), json: json)
        }
        return s
    }

    /// Parses "30m", "1h", "3h", "90s", "1h30m", "7d", "forever"/"∞" → seconds (nil = indefinitely).
    static func parseDuration(_ text: String) -> Int?? {
        let t = text.lowercased()
        if t == "forever" || t == "∞" || t == "indefinitely" { return .some(nil) }
        var total = 0, number = ""
        for ch in t {
            if ch.isNumber { number.append(ch); continue }
            guard let n = Int(number) else { return nil }
            switch ch {
            case "d": total += n * 86400
            case "h": total += n * 3600
            case "m": total += n * 60
            case "s": total += n
            default: return nil
            }
            number = ""
        }
        if !number.isEmpty { guard let n = Int(number) else { return nil }; total += n * 60 } // bare number = minutes
        return total > 0 ? .some(total) : nil
    }
}
