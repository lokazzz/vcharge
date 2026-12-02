import Foundation
import VibeChargeCore

/// Everything the schedule engine persists.
public struct ScheduleState: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// Tasks in the order they were added.
    public var tasks: [ScheduleTask]
    /// Per task ID: the most recent occurrence that has been handled (delivered, skipped or passed while inactive).
    /// Every occurrence at or before this date counts as handled, so each one is delivered at most once.
    public var lastHandled: [String: Date]
    /// Run log, oldest first.
    public var history: [ScheduleRun]

    public init(tasks: [ScheduleTask] = [], lastHandled: [String: Date] = [:], history: [ScheduleRun] = []) {
        self.version = Self.currentVersion
        self.tasks = tasks; self.lastHandled = lastHandled; self.history = history
    }

    private enum CodingKeys: String, CodingKey { case version, tasks, lastHandled, history }

    /// Tolerant decoding: missing keys get defaults, unknown keys are ignored, and individual tasks or runs that
    /// cannot be decoded (e.g. written by a newer version) are dropped instead of failing the whole file.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? Self.currentVersion
        tasks = ((try? c.decodeIfPresent([Lossy<ScheduleTask>].self, forKey: .tasks)) ?? []).compactMap(\.value)
        lastHandled = (try? c.decodeIfPresent([String: Date].self, forKey: .lastHandled)) ?? [:]
        history = ((try? c.decodeIfPresent([Lossy<ScheduleRun>].self, forKey: .history)) ?? []).compactMap(\.value)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(tasks, forKey: .tasks)
        try c.encode(lastHandled, forKey: .lastHandled)
        try c.encode(history, forKey: .history)
    }
}

/// Decodes a value, or nil if it is malformed.
private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// Persistence for `ScheduleEngine`.
public protocol ScheduleStore: Sendable {
    /// Returns the saved state, or an empty state if there is none or it cannot be read. Never throws or crashes.
    func load() -> ScheduleState
    func save(_ state: ScheduleState) throws
}

/// JSON file store. Writes are atomic; the parent directory is created on demand. A corrupt file is copied
/// aside to `<name>.corrupt` and treated as an empty schedule.
public struct FileScheduleStore: ScheduleStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> ScheduleState {
        guard let data = try? Data(contentsOf: url) else { return ScheduleState() }
        do {
            return try JSONDecoder().decode(ScheduleState.self, from: data)
        } catch {
            let backup = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: backup)
            try? data.write(to: backup, options: .atomic)
            return ScheduleState()
        }
    }

    public func save(_ state: ScheduleState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Default (numeric) date encoding: round-trips exactly, unlike ISO 8601 which drops fractional seconds.
        do {
            let data = try encoder.encode(state)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            throw ScheduleError.persistence(error.localizedDescription)
        }
    }
}

/// In-memory store for tests and previews.
public final class MemoryScheduleStore: ScheduleStore, @unchecked Sendable { // mutable state guarded by lock
    private let lock = NSLock()
    private var state: ScheduleState
    private var _saveCount = 0

    public init(_ state: ScheduleState = ScheduleState()) { self.state = state }

    public func load() -> ScheduleState { lock.withLock { state } }

    public func save(_ state: ScheduleState) throws { lock.withLock { self.state = state; _saveCount += 1 } }

    /// Number of `save` calls so far.
    public var saveCount: Int { lock.withLock { _saveCount } }
}
