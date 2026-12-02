import Foundation
import VibeChargeCore

/// Runs an executable and returns its exit status and combined output. Injectable for tests.
public protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String)
}

/// Real `Process`-based runner.
public struct ProcessCommandRunner: CommandRunning {
    public init() {}
    public func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

public enum PowerModeError: Error, Equatable, CustomStringConvertible {
    case highPowerUnsupported
    case commandFailed(arguments: [String], status: Int32, output: String)
    public var description: String {
        switch self {
        case .highPowerUnsupported: "High Power Mode is not supported on this Mac"
        case .commandFailed(let a, let s, let o): "pmset \(a.joined(separator: " ")) failed (\(s)): \(o.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }
}

/// Low Power / High Power Mode per power source (F19) via `pmset`.
///
/// Reading (unprivileged): `pmset -g custom` (sections "Battery Power:" and "AC Power:", keys `lowpowermode`
/// and `powermode`) and `pmset -g cap` (`powermode` listed ⇒ High Power Mode model).
/// `powermode`: 0 = automatic, 1 = low, 2 = high (High Power Mode models only).
///
/// Applying (root): on High Power Mode models `pmset -b|-c powermode N`; elsewhere `pmset -b|-c lowpowermode 0|1`
/// (`high` is rejected there).
public struct PMSetPowerModes: PowerModeControlling {
    public static let pmset = "/usr/bin/pmset"
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = ProcessCommandRunner()) { self.runner = runner }

    // MARK: Pure parsing / mapping

    /// Settings per source parsed from `pmset -g custom`: ["battery": [key: value], "ac": [...]].
    public static func parseCustom(_ text: String) -> (battery: [String: String], ac: [String: String]) {
        var battery: [String: String] = [:], ac: [String: String] = [:]
        var section: Int? // 0 battery, 1 ac
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasSuffix(":") {
                section = line.hasPrefix("Battery Power") ? 0 : line.hasPrefix("AC Power") ? 1 : nil
                continue
            }
            guard let s = section else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let key = String(parts[0]), value = String(parts[parts.count - 1])
            if s == 0 { battery[key] = value } else { ac[key] = value }
        }
        return (battery, ac)
    }

    /// `powermode` appears in the capability list (any section) of `pmset -g cap`.
    public static func supportsHighPower(capabilities text: String) -> Bool {
        text.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "powermode" }
    }

    public static func energyMode(_ settings: [String: String]) -> EnergyMode? {
        if let pm = settings["powermode"].flatMap(Int.init) {
            switch pm { case 0: return .auto; case 1: return .low; case 2: return .high; default: return nil }
        }
        if let lpm = settings["lowpowermode"].flatMap(Int.init) { return lpm != 0 ? .low : .auto }
        return nil
    }

    public static func lowPower(_ settings: [String: String]) -> Bool? {
        if let pm = settings["powermode"].flatMap(Int.init) { return pm == 1 }
        return settings["lowpowermode"].flatMap(Int.init).map { $0 != 0 }
    }

    public static func state(custom: String, capabilities: String) -> PowerModeState {
        let s = parseCustom(custom)
        return PowerModeState(lowPowerOnBattery: lowPower(s.battery), lowPowerOnAdapter: lowPower(s.ac),
                              supportsHighPower: supportsHighPower(capabilities: capabilities),
                              energyModeBattery: energyMode(s.battery), energyModeAdapter: energyMode(s.ac))
    }

    /// `pmset` argument lists for an apply, battery first. nil = leave that source unchanged.
    public static func commands(battery: EnergyMode?, adapter: EnergyMode?, supportsHighPower: Bool) throws -> [[String]] {
        func args(_ flag: String, _ mode: EnergyMode) throws -> [String] {
            if supportsHighPower {
                let n = switch mode { case .auto: "0"; case .low: "1"; case .high: "2" }
                return [flag, "powermode", n]
            }
            switch mode {
            case .auto: return [flag, "lowpowermode", "0"]
            case .low: return [flag, "lowpowermode", "1"]
            case .high: throw PowerModeError.highPowerUnsupported
            }
        }
        var result: [[String]] = []
        if let battery { result.append(try args("-b", battery)) }
        if let adapter { result.append(try args("-c", adapter)) }
        return result
    }

    // MARK: PowerModeControlling

    public func read() async -> PowerModeState {
        let custom = (try? runner.run(Self.pmset, ["-g", "custom"]))?.output ?? ""
        let cap = (try? runner.run(Self.pmset, ["-g", "cap"]))?.output ?? ""
        return Self.state(custom: custom, capabilities: cap)
    }

    public func apply(battery: EnergyMode?, adapter: EnergyMode?) async throws {
        guard battery != nil || adapter != nil else { return }
        let cap = (try? runner.run(Self.pmset, ["-g", "cap"]))?.output ?? ""
        let cmds = try Self.commands(battery: battery, adapter: adapter, supportsHighPower: Self.supportsHighPower(capabilities: cap))
        for args in cmds {
            let r = try runner.run(Self.pmset, args)
            guard r.status == 0 else { throw PowerModeError.commandFailed(arguments: args, status: r.status, output: r.output) }
        }
    }
}
