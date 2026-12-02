import ArgumentParser
import Foundation
import VibeChargeCore
import VibeChargeSchedule

// MARK: - schedule (F08)

struct ScheduleCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "schedule", abstract: "Scheduled actions (wake the Mac if needed).",
        subcommands: [List.self, Add.self, Template.self, Remove.self, Enable.self, Disable.self, Run.self, History.self],
        defaultSubcommand: List.self)

    static func describe(_ a: ScheduleAction) -> String {
        switch a {
        case .setLimit(let v): "set-limit \(v)%"
        case .dischargeTo(let v): "discharge to \(v)%"
        default: a.cliName
        }
    }

    static func render(_ entries: [ScheduleEntry]) -> String {
        guard !entries.isEmpty else { return "no scheduled tasks" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return entries.map { e in
            let t = e.task
            var parts = [String(t.id.prefix(8)), describe(t.action), t.recurrence.rawValue]
            if !t.weekdays.isEmpty {
                let names = Calendar(identifier: .gregorian).shortWeekdaySymbols
                parts.append(t.weekdays.sorted().map { names[($0 - 1) % 7].lowercased() }.joined(separator: ","))
            }
            parts.append(e.nextRun.map { "next \(f.string(from: $0))" } ?? "no next run")
            if !t.active { parts.append("(disabled)") }
            if t.wake { parts.append("wake") }
            if let n = t.name { parts.append("\"\(n)\"") }
            return parts.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    /// Accepts a full id or a unique prefix (as printed by `schedule list`).
    static func resolve(_ idOrPrefix: String, json: Bool) async throws -> String {
        guard case .schedule(let entries) = try await CLI.send(.scheduleList, json: json) else { return idOrPrefix }
        if entries.contains(where: { $0.task.id == idOrPrefix }) { return idOrPrefix }
        let matches = entries.filter { $0.task.id.hasPrefix(idOrPrefix) }
        guard matches.count == 1 else {
            try CLI.fail(DaemonFailure(.usage, matches.isEmpty ? "no scheduled task '\(idOrPrefix)'" : "'\(idOrPrefix)' matches several tasks; use more characters"), json: json)
        }
        return matches[0].task.id
    }

    struct List: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            guard case .schedule(let entries) = try await CLI.send(.scheduleList, json: output.json) else { return }
            if output.json { try CLI.printJSON(entries) } else { CLI.ctx.stdout(ScheduleCommand.render(entries)) }
        }
    }

    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a scheduled action.",
            discussion: "Example: vcharge schedule add --action set-limit --value 100 --at 07:00 --repeat weekdays")
        @OptionGroup var output: OutputOptions
        @Option(help: "set-limit, calibrate, topup, pause, discharge, lpm-on or lpm-off") var action: String
        @Option(help: "Percent for set-limit and discharge.") var value: Int?
        @Option(help: "Time of day, HH:MM (24 h).") var at: String
        @Option(help: "First day, YYYY-MM-DD (default: the next time --at comes round).") var date: String?
        @Option(name: .customLong("repeat"), help: "once, daily, weekdays, weekly, biweekly, monthly or yearly") var recurrence = "once"
        @Option(help: "Days for weekly/biweekly, e.g. mon,wed,fri.") var days: String?
        @Option(help: "A label shown in lists.") var name: String?
        @Flag(inversion: .prefixedNo, help: "Wake the Mac for this task.") var wake = true

        func run() async throws {
            let task: ScheduleTask
            do {
                task = try ScheduleParsing.task(action: action, value: value, at: at, date: date, repeat: recurrence,
                                                days: days, wake: wake, now: Date(), calendar: .autoupdatingCurrent, name: name)
            } catch let e as ScheduleError { throw ValidationError(e.description) }
            try CLI.printMessage(try await CLI.send(.scheduleAdd(task), json: output.json), json: output.json)
        }
    }

    struct Template: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a ready-made schedule: monthly-calibration or biweekly-calibration.")
        @OptionGroup var output: OutputOptions
        @Argument(help: "monthly-calibration or biweekly-calibration") var name: String
        @Option(help: "Time of day, HH:MM.") var at = "10:00"
        @Option(help: "First day, YYYY-MM-DD (default: the next time --at comes round).") var date: String?
        @Flag(inversion: .prefixedNo, help: "Wake the Mac for this task.") var wake = true

        func run() async throws {
            let task: ScheduleTask
            do {
                let first = try ScheduleParsing.task(action: "calibrate", value: nil, at: at, date: date, repeat: "once",
                                                     days: nil, wake: wake, now: Date(), calendar: .autoupdatingCurrent)
                task = try ScheduleTemplates.template(named: name, start: first.start, wake: wake)
            } catch let e as ScheduleError { throw ValidationError(e.description) }
            try CLI.printMessage(try await CLI.send(.scheduleAdd(task), json: output.json), json: output.json)
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm", abstract: "Delete a scheduled task.")
        @OptionGroup var output: OutputOptions
        @Argument var id: String
        func run() async throws {
            let full = try await ScheduleCommand.resolve(id, json: output.json)
            try CLI.printMessage(try await CLI.send(.scheduleRemove(id: full), json: output.json), json: output.json)
        }
    }

    struct Enable: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Argument var id: String
        func run() async throws {
            let full = try await ScheduleCommand.resolve(id, json: output.json)
            try CLI.printMessage(try await CLI.send(.scheduleSetActive(id: full, active: true), json: output.json), json: output.json)
        }
    }

    struct Disable: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Argument var id: String
        func run() async throws {
            let full = try await ScheduleCommand.resolve(id, json: output.json)
            try CLI.printMessage(try await CLI.send(.scheduleSetActive(id: full, active: false), json: output.json), json: output.json)
        }
    }

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Run a scheduled task now.")
        @OptionGroup var output: OutputOptions
        @Argument var id: String
        func run() async throws {
            let full = try await ScheduleCommand.resolve(id, json: output.json)
            try CLI.printMessage(try await CLI.send(.scheduleRun(id: full), json: output.json), json: output.json)
        }
    }

    struct History: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        @Option(name: .shortAndLong) var limit = 20
        func run() async throws {
            guard case .scheduleHistory(let runs) = try await CLI.send(.scheduleHistory(limit: limit), json: output.json) else { return }
            if output.json { try CLI.printJSON(runs); return }
            if runs.isEmpty { CLI.ctx.stdout("no runs yet"); return }
            let f = ISO8601DateFormatter()
            for r in runs {
                CLI.ctx.stdout("\(f.string(from: r.ranAt))  \(String(r.taskID.prefix(8)))  \(ScheduleCommand.describe(r.action))  \(r.outcome)\(r.caughtUp ? " (caught up)" : "")")
            }
        }
    }
}
