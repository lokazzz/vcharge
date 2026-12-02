import ArgumentParser
import Foundation
import VibeChargeCore

extension VCharge {
    /// Parses and runs one invocation, returning the process exit code. Used by `main` and by tests.
    public static func run(arguments: [String]) async -> Int32 {
        if let (host, rest) = RemoteHost.extract(arguments) {
            return RemoteHost.run(host: host, arguments: rest)
        }
        do {
            var command = try parseAsRoot(arguments)
            if var async = command as? any AsyncParsableCommand {
                try await async.run()
            } else {
                try command.run()
            }
            return 0
        } catch {
            var code = exitCode(for: error)
            // PID §6.6: usage errors are exit 2 (ArgumentParser uses EX_USAGE = 64).
            if code == .validationFailure { code = ExitCode(2) }
            let message = fullMessage(for: error)
            if !message.isEmpty {
                if code == .success { CLIContext.current.stdout(message) } // --help, --version
                else { CLIContext.current.stderr(message) }
            }
            return code.rawValue
        }
    }
}

/// `vcharge --host <ssh-alias> <command…>` (PID §6.7): runs vcharge on another Mac over SSH.
/// `status` is fetched as JSON and rendered locally; other commands pass their output through.
enum RemoteHost {
    /// Returns the host and the remaining arguments when `--host X` / `--host=X` precedes the subcommand.
    static func extract(_ args: [String]) -> (String, [String])? {
        var rest: [String] = []
        var host: String?
        var i = 0
        while i < args.count {
            let a = args[i]
            if host == nil, a == "--host", i + 1 < args.count { host = args[i + 1]; i += 2; continue }
            if host == nil, a.hasPrefix("--host=") { host = String(a.dropFirst(7)); i += 1; continue }
            if !a.hasPrefix("-") && host == nil { return nil } // first subcommand reached without --host
            rest.append(a); i += 1
        }
        guard let host, !host.isEmpty, !host.hasPrefix("-") else { return nil }
        return (host, rest)
    }

    /// POSIX single-quote escaping for the remote shell.
    static func quote(_ s: String) -> String {
        s.range(of: #"^[A-Za-z0-9_./:=@%+-]+$"#, options: .regularExpression) != nil ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func remoteCommand(_ args: [String], vcharge: String) -> String {
        ([vcharge] + args).map(quote).joined(separator: " ")
    }

    static func run(host: String, arguments: [String]) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        let remote = env["VCHARGE_REMOTE_PATH"] ?? "/usr/local/bin/vcharge"
        let renderStatusLocally = arguments.first == "status" && !arguments.contains("--json") && !arguments.contains("--watch")
            && !arguments.contains("--help") && !arguments.contains("-h")
        let remoteArgs = renderStatusLocally ? arguments + ["--json"] : arguments

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let tty = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        // "--" stops ssh option parsing so a hostile alias cannot inject ssh options.
        p.arguments = (tty && !renderStatusLocally ? ["-t"] : ["-o", "BatchMode=yes"]) + ["--", host, remoteCommand(remoteArgs, vcharge: remote)]
        let pipe = Pipe()
        if renderStatusLocally { p.standardOutput = pipe }
        do { try p.run() } catch {
            CLIContext.current.stderr("vcharge: cannot run ssh: \(error)")
            return VChargeExitCode.daemonUnreachable.rawValue
        }
        let data = renderStatusLocally ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
        p.waitUntilExit()
        let status = p.terminationStatus
        if status == 255 { // ssh itself failed (connection, auth)
            CLIContext.current.stderr("vcharge: ssh to '\(host)' failed")
            return VChargeExitCode.daemonUnreachable.rawValue
        }
        if renderStatusLocally {
            if let s = try? VChargeJSON.decoder().decode(StatusSnapshot.self, from: data) {
                CLIContext.current.stdout(StatusRenderer.render(s, color: isatty(STDOUT_FILENO) == 1))
            } else {
                CLIContext.current.stdout(String(decoding: data, as: UTF8.self))
            }
        }
        return status
    }
}
