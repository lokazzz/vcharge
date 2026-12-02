import Foundation
import SQLite3

/// Thin wrapper over a `sqlite3*` handle. Not thread-safe: owned and serialised by `SQLiteHistoryStore`.
/// Prepared statements are cached per SQL string and finalized before the handle is closed in `deinit`.
final class SQLiteConnection {
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    /// `path` is a file path, or ":memory:" for a private in-memory database.
    init(path: String) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close_v2(handle)
            throw HistoryStoreError.openFailed(code: rc, message: message)
        }
        db = handle
        sqlite3_extended_result_codes(handle, 1)
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        sqlite3_close_v2(db)
    }

    var lastErrorMessage: String { db.map { String(cString: sqlite3_errmsg($0)) } ?? "database closed" }

    func error(_ operation: String, _ code: Int32) -> HistoryStoreError {
        .sqlite(operation: operation, code: code, message: lastErrorMessage)
    }

    /// Runs parameterless SQL (DDL, pragmas, transaction control). Never used with caller-supplied values.
    func execute(_ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw error("exec", rc) }
    }

    /// Runs `body` with a cached prepared statement. The statement is always reset and its bindings cleared
    /// afterwards (also on error) so no read transaction stays pinned.
    func withStatement<T>(_ sql: String, _ body: (Statement) throws -> T) throws -> T {
        let raw: OpaquePointer
        if let cached = statements[sql] {
            raw = cached
        } else {
            var prepared: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &prepared, nil)
            guard rc == SQLITE_OK, let prepared else {
                sqlite3_finalize(prepared)
                throw error("prepare", rc)
            }
            statements[sql] = prepared
            raw = prepared
        }
        defer {
            sqlite3_reset(raw)
            sqlite3_clear_bindings(raw)
        }
        return try body(Statement(raw: raw, connection: self))
    }

    /// Runs `body` inside `BEGIN IMMEDIATE … COMMIT`, rolling back if it throws.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Reads a single integer from a parameterless query (e.g. a pragma).
    func scalarInt(_ sql: String) throws -> Int64 {
        try withStatement(sql) { statement in
            guard try statement.step() else { return 0 }
            return statement.int64(0)
        }
    }

    struct Statement {
        let raw: OpaquePointer
        unowned let connection: SQLiteConnection

        func bind(_ index: Int32, _ value: Int64) throws {
            let rc = sqlite3_bind_int64(raw, index, value)
            guard rc == SQLITE_OK else { throw connection.error("bind", rc) }
        }

        func bind(_ index: Int32, _ value: Int?) throws {
            let rc = value.map { sqlite3_bind_int64(raw, index, Int64($0)) } ?? sqlite3_bind_null(raw, index)
            guard rc == SQLITE_OK else { throw connection.error("bind", rc) }
        }

        func bind(_ index: Int32, _ value: Double?) throws {
            let rc: Int32
            if let value, value.isFinite {
                rc = sqlite3_bind_double(raw, index, value)
            } else {
                rc = sqlite3_bind_null(raw, index)  // NaN/inf readings are stored as missing
            }
            guard rc == SQLITE_OK else { throw connection.error("bind", rc) }
        }

        /// Steps once. Returns true when a row is available, false when done.
        func step() throws -> Bool {
            let rc = sqlite3_step(raw)
            switch rc {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw connection.error("step", rc)
            }
        }

        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(raw, column) == SQLITE_NULL }
        func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(raw, column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(raw, column) }
    }
}
