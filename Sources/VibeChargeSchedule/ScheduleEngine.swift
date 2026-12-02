import Foundation
import VibeChargeCore

/// An occurrence the daemon should execute now.
public struct DueTask: Sendable, Equatable {
    public var task: ScheduleTask
    public var scheduledFor: Date
    /// True when the occurrence was missed (e.g. the Mac was asleep or off) and is being caught up.
    public var caughtUp: Bool

    public init(task: ScheduleTask, scheduledFor: Date, caughtUp: Bool) {
        self.task = task; self.scheduledFor = scheduledFor; self.caughtUp = caughtUp
    }
}

extension ScheduleRun {
    /// Outcome recorded for a missed occurrence that was not caught up.
    public static let skippedMissedOutcome = "skipped (missed)"
}

/// Schedule bookkeeping (F08): task list, next runs, due/catch-up decisions and the run log.
///
/// The engine never executes actions. The daemon polls `due(now:catchUp:)` (e.g. every minute and after every
/// wake/boot), executes what it returns, reports back with `recordRun(_:)`, and registers a wake timer for
/// `nextWakeDate(now:)` (PID D4).
///
/// Delivery semantics:
/// - An occurrence is due once `now >= scheduledFor`. Each occurrence is returned by `due` at most once; the
///   per-task "last handled" marker is persisted before `due` returns.
/// - An occurrence is *on time* while `now - scheduledFor <= missedTolerance` (default 15 min); older ones are
///   *missed*. If a task has several unhandled occurrences, at most one `DueTask` is returned per task per call:
///   the latest occurrence if it is on time (it supersedes older missed ones); otherwise, with `catchUp`, the
///   most recent missed occurrence with `caughtUp == true`.
/// - Without `catchUp`, missed occurrences that are not executed are marked handled and one
///   `ScheduleRun` with outcome `"skipped (missed)"` is logged per task per call (for the most recent of them).
///   With `catchUp`, older missed occurrences are covered by the caught-up run and are not logged.
/// - Inactive tasks are never due. Occurrences that pass while a task is inactive are marked handled silently,
///   so re-enabling a task does not produce a burst of missed runs.
/// - A `.once` task becomes inactive when its occurrence is delivered or skipped.
///
/// Thread-safe: all state is guarded by a lock and the API is synchronous.
public final class ScheduleEngine: @unchecked Sendable { // mutable state guarded by lock
    /// Default window after the due time within which an occurrence still counts as on time.
    public static let defaultMissedTolerance: TimeInterval = 15 * 60
    /// How far back `due` looks for unhandled occurrences. Longer than a year so yearly tasks are always found.
    static let lookback: TimeInterval = 400 * 86_400

    private let store: any ScheduleStore
    private let calendar: Calendar
    private let historyLimit: Int
    private let missedTolerance: TimeInterval
    private let lock = NSLock()
    private var state: ScheduleState
    private var _lastSaveError: ScheduleError?

    public init(store: any ScheduleStore, calendar: Calendar = .current, historyLimit: Int = 500,
                missedTolerance: TimeInterval = ScheduleEngine.defaultMissedTolerance) {
        self.store = store
        self.calendar = calendar
        self.historyLimit = max(0, historyLimit)
        self.missedTolerance = max(0, missedTolerance)
        var loaded = store.load()
        let ids = Set(loaded.tasks.map(\.id))
        loaded.lastHandled = loaded.lastHandled.filter { ids.contains($0.key) }
        if loaded.history.count > self.historyLimit { loaded.history.removeFirst(loaded.history.count - self.historyLimit) }
        self.state = loaded
    }

    /// The error of the most recent failed save from a non-throwing call (`due`, `recordRun`), cleared on success.
    public var lastSaveError: ScheduleError? { lock.withLock { _lastSaveError } }

    // MARK: - Tasks

    /// All tasks in insertion order, with their next run strictly after `now` (nil when inactive or exhausted).
    public func list(now: Date) -> [ScheduleEntry] {
        lock.withLock {
            state.tasks.map { ScheduleEntry(task: $0, nextRun: nextRun(of: $0, now: now)) }
        }
    }

    public func task(id: String) -> ScheduleTask? {
        lock.withLock { state.tasks.first { $0.id == id } }
    }

    /// Validates and adds a task. If `now` is given, occurrences strictly before it are treated as already
    /// handled (so a recurring task whose `start` lies in the past is not reported as missed).
    public func add(_ task: ScheduleTask, now: Date? = nil) throws {
        try ScheduleValidation.validate(task)
        try lock.withLock {
            guard !state.tasks.contains(where: { $0.id == task.id }) else { throw ScheduleError.duplicateID(task.id) }
            var next = state
            next.tasks.append(task)
            next.lastHandled[task.id] = nil
            if let now, let latest = Self.pending(task, marker: nil, now: now, calendar: calendar).last(where: { $0 < now }) {
                next.lastHandled[task.id] = latest
            }
            try commit(next)
        }
    }

    public func remove(id: String) throws {
        try lock.withLock {
            guard let index = state.tasks.firstIndex(where: { $0.id == id }) else { throw ScheduleError.taskNotFound(id) }
            var next = state
            next.tasks.remove(at: index)
            next.lastHandled[id] = nil
            try commit(next)
        }
    }

    /// Enables or disables a task. When enabling with `now`, occurrences strictly before `now` are treated as
    /// already handled.
    public func setActive(id: String, active: Bool, now: Date? = nil) throws {
        try lock.withLock {
            guard let index = state.tasks.firstIndex(where: { $0.id == id }) else { throw ScheduleError.taskNotFound(id) }
            var next = state
            next.tasks[index].active = active
            if active, let now {
                let task = next.tasks[index]
                if let latest = Self.pending(task, marker: next.lastHandled[id], now: now, calendar: calendar).last(where: { $0 < now }) {
                    next.lastHandled[id] = latest
                }
            }
            try commit(next)
        }
    }

    // MARK: - Due

    /// Occurrences to execute now, ordered by scheduled time. Marks them (and any skipped ones) handled.
    public func due(now: Date, catchUp: Bool) -> [DueTask] {
        lock.withLock {
            var next = state
            var result: [DueTask] = []
            for (index, task) in state.tasks.enumerated() {
                let marker = state.lastHandled[task.id]
                let pending = Self.pending(task, marker: marker, now: now, calendar: calendar)
                guard let latest = pending.last else { continue }
                next.lastHandled[task.id] = latest
                guard task.active else { continue }

                let onTime = now.timeIntervalSince(latest) <= missedTolerance
                var skipped: Date?
                if onTime {
                    result.append(DueTask(task: task, scheduledFor: latest, caughtUp: false))
                    if !catchUp { skipped = pending.dropLast().last }
                } else if catchUp {
                    result.append(DueTask(task: task, scheduledFor: latest, caughtUp: true))
                } else {
                    skipped = latest
                }
                if let skipped {
                    next.history.append(ScheduleRun(taskID: task.id, action: task.action, scheduledFor: skipped, ranAt: now,
                                                    outcome: ScheduleRun.skippedMissedOutcome, caughtUp: false))
                }
                if task.recurrence == .once { next.tasks[index].active = false }
            }
            trimHistory(&next)
            if next != state { commitBestEffort(next) }
            return result.sorted { $0.scheduledFor < $1.scheduledFor }
        }
    }

    /// Earliest next run among active tasks with `wake == true`, strictly after `now`.
    public func nextWakeDate(now: Date) -> Date? {
        lock.withLock {
            state.tasks.filter(\.wake).compactMap { nextRun(of: $0, now: now) }.min()
        }
    }

    // MARK: - History

    /// Appends a run to the log (bounded to `historyLimit`, oldest dropped first).
    public func recordRun(_ run: ScheduleRun) {
        lock.withLock {
            var next = state
            next.history.append(run)
            trimHistory(&next)
            commitBestEffort(next)
        }
    }

    /// The most recent `limit` runs (all if nil), newest last.
    public func history(limit: Int? = nil) -> [ScheduleRun] {
        lock.withLock {
            guard let limit else { return state.history }
            return Array(state.history.suffix(max(0, limit)))
        }
    }

    // MARK: - Internals (call with lock held)

    private func nextRun(of task: ScheduleTask, now: Date) -> Date? {
        guard task.active else { return nil }
        let after = max(now, state.lastHandled[task.id] ?? .distantPast)
        return ScheduleCalculator.nextOccurrence(of: task, after: after, calendar: calendar)
    }

    /// Unhandled occurrences `o` with `marker < o <= now`, ascending. Only the last ~400 days are considered
    /// (enough to find the latest occurrence of any recurrence), except for one-time tasks.
    static func pending(_ task: ScheduleTask, marker: Date?, now: Date, calendar: Calendar) -> [Date] {
        var lower = now.addingTimeInterval(-lookback)
        if task.recurrence == .once { lower = min(lower, task.start) }
        if let marker { lower = max(lower, marker) }
        let occurrences = ScheduleCalculator.occurrences(of: task, between: lower, and: now, calendar: calendar)
        guard let marker else { return occurrences }
        return occurrences.filter { $0 > marker }
    }

    private func trimHistory(_ s: inout ScheduleState) {
        if s.history.count > historyLimit { s.history.removeFirst(s.history.count - historyLimit) }
    }

    private func commit(_ next: ScheduleState) throws {
        do { try store.save(next) } catch let error as ScheduleError { throw error } catch {
            throw ScheduleError.persistence(error.localizedDescription)
        }
        state = next
        _lastSaveError = nil
    }

    /// Applies `next` in memory even if saving fails (in-memory state stays authoritative).
    private func commitBestEffort(_ next: ScheduleState) {
        state = next
        do { try store.save(next); _lastSaveError = nil } catch let error as ScheduleError { _lastSaveError = error } catch {
            _lastSaveError = .persistence(error.localizedDescription)
        }
    }
}
