import Foundation
import SQLite3
import VibeChargeCore

/// Telemetry history backed by SQLite (PID §7.1: 60 s samples, 90-day retention).
///
/// - One row per stored sample in `samples`, keyed by whole unix seconds (`time INTEGER PRIMARY KEY`, which
///   is SQLite's rowid and therefore already the time index; no separate index is needed).
/// - Throttling is time-only: a sample less than `minimumInterval` after the last stored one is dropped,
///   regardless of plug state or level changes. A sample dated before the last stored one (clock moved
///   backwards) is stored. Callers that sample on a timer should tick somewhat faster than
///   `minimumInterval`, otherwise timer jitter can drop alternate samples.
/// - `query` downsamples by averaging into equal time buckets in SQL when more than `maxPoints` rows match.
/// - `record` and `prune` cannot throw (protocol shape); failures are kept in `lastError`.
public actor SQLiteHistoryStore: HistoryRecording {
    /// Schema version written to `PRAGMA user_version`.
    public static let schemaVersion = 1

    /// Migrations by target version. Each runs once, in order, inside one transaction with the version bump.
    /// Append new entries (version 2, 3, …); never edit a shipped one.
    static let migrations: [(version: Int, statements: [String])] = [
        (1, [
            """
            CREATE TABLE IF NOT EXISTS samples (
                time          INTEGER PRIMARY KEY NOT NULL,
                level         INTEGER,
                temperature   REAL,
                battery_w     REAL,
                system_load_w REAL,
                adapter_w     REAL,
                max_capacity  INTEGER,
                cycles        INTEGER
            )
            """,
        ]),
    ]

    public nonisolated let minimumInterval: TimeInterval
    public nonisolated let retention: TimeInterval

    private let connection: SQLiteConnection
    private var lastStoredTime: Int64?
    /// The most recent failure from `record`/`prune` (which cannot throw), or nil.
    public private(set) var lastError: HistoryStoreError?

    private static let insertSQL = """
        INSERT OR REPLACE INTO samples
            (time, level, temperature, battery_w, system_load_w, adapter_w, max_capacity, cycles)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        """

    /// Opens (creating if needed) the database at `url`; `nil` opens a private in-memory database.
    /// Creates the parent directory, sets the file mode to 0644, enables WAL and migrates the schema.
    public init(url: URL?, minimumInterval: TimeInterval = 60, retention: TimeInterval = 90 * 86_400) throws {
        self.minimumInterval = minimumInterval
        self.retention = retention

        let path: String
        if let url {
            let directory = url.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                throw HistoryStoreError.fileSystem("cannot create directory: \(error.localizedDescription)")
            }
            path = url.path
        } else {
            path = ":memory:"
        }

        let connection = try SQLiteConnection(path: path)
        // Returns the resulting mode as a row ("wal", or "memory" for in-memory databases); both are fine.
        _ = try connection.withStatement("PRAGMA journal_mode = WAL") { try $0.step() }
        try connection.execute("PRAGMA synchronous = NORMAL")
        try Self.migrate(connection)

        if url != nil {
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            } catch {
                throw HistoryStoreError.fileSystem("cannot set permissions: \(error.localizedDescription)")
            }
        }

        let lastTime: Int64? = try connection.withStatement("SELECT MAX(time) FROM samples") { statement in
            guard try statement.step(), !statement.isNull(0) else { return nil }
            return statement.int64(0)
        }
        self.connection = connection
        self.lastStoredTime = lastTime
    }

    private static func migrate(_ connection: SQLiteConnection) throws {
        let current = Int(try connection.scalarInt("PRAGMA user_version"))
        guard current <= schemaVersion else {
            throw HistoryStoreError.unsupportedSchemaVersion(found: current, supported: schemaVersion)
        }
        for migration in migrations where migration.version > current {
            try connection.transaction {
                for sql in migration.statements { try connection.execute(sql) }
                // PRAGMA values cannot be bound; this interpolates a compile-time constant from `migrations`.
                try connection.execute("PRAGMA user_version = \(migration.version)")
            }
        }
    }

    // MARK: - HistoryRecording

    public func record(_ telemetry: BatteryTelemetry, at date: Date) async {
        do {
            try recordBatch([(date, telemetry)])
        } catch let error as HistoryStoreError {
            lastError = error
        } catch {
            lastError = .sqlite(operation: "record", code: SQLITE_ERROR, message: "\(error)")
        }
    }

    /// Stores many samples in one transaction, applying the same throttle as `record` in array order.
    /// Returns the number of samples stored. On failure nothing is stored.
    @discardableResult
    public func recordBatch(_ samples: [(date: Date, telemetry: BatteryTelemetry)]) throws -> Int {
        var last = lastStoredTime
        var rows: [HistoryRow] = []
        rows.reserveCapacity(samples.count)
        for sample in samples {
            let time = HistoryMath.unixSeconds(sample.date)
            guard HistoryMath.shouldStore(time: time, lastStored: last, minimumInterval: minimumInterval) else { continue }
            rows.append(HistoryRow(time: time, telemetry: sample.telemetry))
            last = time
        }
        guard !rows.isEmpty else { return 0 }

        let connection = self.connection
        try connection.transaction {
            try connection.withStatement(Self.insertSQL) { statement in
                for row in rows {
                    try statement.bind(1, row.time)
                    try statement.bind(2, row.level as Int?)
                    try statement.bind(3, row.temperature)
                    try statement.bind(4, row.batteryW)
                    try statement.bind(5, row.systemLoadW)
                    try statement.bind(6, row.adapterW)
                    try statement.bind(7, row.maxCapacity)
                    try statement.bind(8, row.cycles)
                    _ = try statement.step()
                    sqlite3_reset(statement.raw)
                }
            }
        }
        lastStoredTime = last
        return rows.count
    }

    public func query(_ metric: HistoryMetric, since: Date, until: Date, maxPoints: Int) async throws -> HistorySeries {
        try querySync(metric, since: since, until: until, maxPoints: maxPoints)
    }

    private func querySync(_ metric: HistoryMetric, since: Date, until: Date, maxPoints: Int) throws -> HistorySeries {
        let lower = HistoryMath.lowerBound(since)
        let upper = HistoryMath.unixSeconds(until)
        guard lower <= upper else { return HistorySeries(metric: metric, points: []) }
        let limit = max(maxPoints, 1)
        // Column names come from a fixed switch, never from caller input; values are always bound.
        let column = Self.column(for: metric)
        let filter = "FROM samples WHERE time BETWEEN ?1 AND ?2 AND \(column) IS NOT NULL"

        let stats: (count: Int64, min: Int64, max: Int64) = try connection.withStatement(
            "SELECT COUNT(*), MIN(time), MAX(time) \(filter)"
        ) { statement in
            try statement.bind(1, lower)
            try statement.bind(2, upper)
            guard try statement.step(), statement.int64(0) > 0 else { return (0, 0, 0) }
            return (statement.int64(0), statement.int64(1), statement.int64(2))
        }
        guard stats.count > 0 else { return HistorySeries(metric: metric, points: []) }

        let points: [HistoryPoint]
        if stats.count <= Int64(limit) {
            points = try connection.withStatement("SELECT time, \(column) \(filter) ORDER BY time") { statement in
                try statement.bind(1, lower)
                try statement.bind(2, upper)
                var result: [HistoryPoint] = []
                result.reserveCapacity(Int(stats.count))
                while try statement.step() {
                    result.append(HistoryPoint(date: Date(timeIntervalSince1970: Double(statement.int64(0))),
                                               value: statement.double(1)))
                }
                return result
            }
        } else {
            // Buckets are anchored on the first matching sample, so open-ended bounds (e.g. .distantPast)
            // still spread the data over up to `limit` buckets. Each point is the mean time and mean value.
            let width = HistoryMath.bucketWidth(minTime: stats.min, maxTime: stats.max, maxPoints: limit)
            let sql = "SELECT AVG(time), AVG(\(column)) \(filter) GROUP BY (time - ?3) / ?4 ORDER BY MIN(time)"
            points = try connection.withStatement(sql) { statement in
                try statement.bind(1, lower)
                try statement.bind(2, upper)
                try statement.bind(3, stats.min)
                try statement.bind(4, width)
                var result: [HistoryPoint] = []
                result.reserveCapacity(limit)
                while try statement.step() {
                    result.append(HistoryPoint(date: Date(timeIntervalSince1970: statement.double(0)),
                                               value: statement.double(1)))
                }
                return result
            }
        }
        return HistorySeries(metric: metric, points: points)
    }

    /// Deletes samples older than `now - retention`. A sample exactly at the cutoff is kept.
    public func prune(now: Date) async {
        do {
            let cutoff = HistoryMath.unixSeconds(now.addingTimeInterval(-retention))
            try connection.withStatement("DELETE FROM samples WHERE time < ?1") { statement in
                try statement.bind(1, cutoff)
                _ = try statement.step()
            }
        } catch let error as HistoryStoreError {
            lastError = error
        } catch {
            lastError = .sqlite(operation: "prune", code: SQLITE_ERROR, message: "\(error)")
        }
    }

    // MARK: - Introspection

    /// Number of stored samples.
    public func sampleCount() throws -> Int {
        Int(try connection.scalarInt("SELECT COUNT(*) FROM samples"))
    }

    /// The schema version stored in the database (`PRAGMA user_version`).
    public func storedSchemaVersion() throws -> Int {
        Int(try connection.scalarInt("PRAGMA user_version"))
    }

    static func column(for metric: HistoryMetric) -> String {
        switch metric {
        case .level: "level"
        case .temperature: "temperature"
        case .power: "battery_w"
        case .systemLoad: "system_load_w"
        case .adapterPower: "adapter_w"
        case .capacity: "max_capacity"
        case .cycles: "cycles"
        }
    }
}
