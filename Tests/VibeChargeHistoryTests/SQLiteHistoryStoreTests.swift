import Foundation
import SQLite3
import Testing
import VibeChargeCore
@testable import VibeChargeHistory

/// Reads a single integer or text value from a database file with the raw C API.
private func rawPragma(_ path: String, _ sql: String) -> String? {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close_v2(db); return nil }
    defer { sqlite3_close_v2(db) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
    return String(cString: text)
}

private func rawExecute(_ path: String, _ sql: String) -> Bool {
    var db: OpaquePointer?
    defer { sqlite3_close_v2(db) }
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return false }
    return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
}

@Suite("SQLite history store")
struct SQLiteHistoryStoreTests {
    @Test("Creates the parent directory, sets 0644, WAL and the schema version")
    func fileSetup() async throws {
        let (directory, cleanup) = makeTemporaryDirectory()
        defer { cleanup() }
        let url = directory.appendingPathComponent("nested/deeper/history.sqlite")
        let store = try SQLiteHistoryStore(url: url)
        #expect(try await store.storedSchemaVersion() == SQLiteHistoryStore.schemaVersion)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o644)
        #expect(rawPragma(url.path, "PRAGMA user_version") == "1")
        #expect(rawPragma(url.path, "PRAGMA journal_mode") == "wal")
        #expect(await store.lastError == nil)
    }

    @Test("Samples and the throttle survive closing and reopening the file")
    func persistence() async throws {
        let (directory, cleanup) = makeTemporaryDirectory()
        defer { cleanup() }
        let url = directory.appendingPathComponent("history.sqlite")
        do {
            let store = try SQLiteHistoryStore(url: url)
            await store.record(telemetry(level: 60, temperature: 30, cycles: 5), at: at(0))
            await store.record(telemetry(level: 61, temperature: 31, cycles: 5), at: at(60))
        }
        let reopened = try SQLiteHistoryStore(url: url)
        #expect(try await reopened.sampleCount() == 2)
        // Throttle is seeded from the newest stored sample.
        await reopened.record(telemetry(level: 99), at: at(90))
        await reopened.record(telemetry(level: 62), at: at(120))
        let series = try await reopened.query(.level, since: .distantPast, until: .distantFuture, maxPoints: 10)
        #expect(values(series) == [60, 61, 62])
        #expect(values(try await reopened.query(.temperature, since: at(0), until: at(120), maxPoints: 10)) == [30, 31])
        #expect(await reopened.lastError == nil)
    }

    @Test("Refuses a database written with a newer schema")
    func newerSchemaRejected() throws {
        let (directory, cleanup) = makeTemporaryDirectory()
        defer { cleanup() }
        let url = directory.appendingPathComponent("history.sqlite")
        _ = try SQLiteHistoryStore(url: url)
        #expect(rawExecute(url.path, "PRAGMA user_version = 99"))
        #expect(throws: HistoryStoreError.unsupportedSchemaVersion(found: 99, supported: 1)) {
            _ = try SQLiteHistoryStore(url: url)
        }
    }

    @Test("Migrates an empty pre-versioned database")
    func migratesVersionZero() async throws {
        let (directory, cleanup) = makeTemporaryDirectory()
        defer { cleanup() }
        let url = directory.appendingPathComponent("history.sqlite")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        sqlite3_close_v2(db)
        let store = try SQLiteHistoryStore(url: url)
        #expect(try await store.storedSchemaVersion() == 1)
        await store.record(telemetry(level: 1), at: t0)
        #expect(try await store.sampleCount() == 1)
    }

    @Test("Open failures surface the SQLite error")
    func openFailure() throws {
        let (directory, cleanup) = makeTemporaryDirectory()
        defer { cleanup() }
        // The database path is an existing directory.
        let url = directory.appendingPathComponent("is-a-directory")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(throws: HistoryStoreError.self) { _ = try SQLiteHistoryStore(url: url) }
    }

    @Test("recordBatch throttles like record and returns the stored count")
    func batch() async throws {
        let store = try SQLiteHistoryStore(url: nil)
        let samples = [0.0, 10, 60, 61, 125].map { (date: at($0), telemetry: telemetry(level: Int($0) % 100)) }
        #expect(try await store.recordBatch(samples) == 3)
        #expect(try await store.recordBatch([(at(130), telemetry())]) == 0)
        #expect(try await store.sampleCount() == 3)
    }

    @Test("90 days of 60 s samples: batch insert and a 200-point query under 200 ms")
    func performance() async throws {
        let store = try SQLiteHistoryStore(url: nil)
        let samples = (0..<(90 * 1_440)).map { i in
            (date: at(Double(i) * 60), telemetry: telemetry(level: i % 101, temperature: 30 + Double(i % 10)))
        }
        #expect(try await store.recordBatch(samples) == 129_600)
        let clock = ContinuousClock()
        var series = HistorySeries(metric: .level, points: [])
        let elapsed = try await clock.measure {
            series = try await store.query(.level, since: at(0), until: at(90 * 86_400), maxPoints: 200)
        }
        #expect(series.points.count <= 200)
        #expect(series.points.count >= 190)
        #expect(elapsed < .milliseconds(200), "query took \(elapsed)")
    }
}
