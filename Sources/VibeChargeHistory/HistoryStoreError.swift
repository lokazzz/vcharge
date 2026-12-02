import Foundation

/// Errors raised by the history stores. SQLite failures carry the SQLite result code and message.
public enum HistoryStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The database could not be opened.
    case openFailed(code: Int32, message: String)
    /// A SQLite call failed. `operation` names the step (e.g. "prepare", "step", "exec").
    case sqlite(operation: String, code: Int32, message: String)
    /// The database was written by a newer build with a schema this build does not understand.
    case unsupportedSchemaVersion(found: Int, supported: Int)
    /// Creating the parent directory or setting file permissions failed.
    case fileSystem(String)

    public var description: String {
        switch self {
        case let .openFailed(code, message):
            "history: cannot open database (sqlite \(code)): \(message)"
        case let .sqlite(operation, code, message):
            "history: sqlite \(operation) failed (\(code)): \(message)"
        case let .unsupportedSchemaVersion(found, supported):
            "history: database schema version \(found) is newer than supported version \(supported)"
        case let .fileSystem(message):
            "history: file system error: \(message)"
        }
    }
}
