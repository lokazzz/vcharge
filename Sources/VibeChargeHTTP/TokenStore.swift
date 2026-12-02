import CryptoKit
import Foundation
import Security
import VibeChargeCore

/// Bearer tokens for the HTTP API (PID §6.8, §14.3).
///
/// Tokens are shown once on creation and only their SHA-256 hashes are persisted (JSON, mode 0600).
/// Format: `vct_` + base64url(32 random bytes), no padding.
///
/// Conforms to Core's `APITokenManaging`, so the daemon can serve `vcharge api token …` / `vcharge api cert`
/// from the same instance the HTTP server authenticates against (revocations take effect immediately).
/// `lastUsed` is tracked in memory only (not persisted, to avoid a file write per request).
public actor TokenStore: APITokenManaging {
    public typealias TokenInfo = APITokenInfo

    public enum TokenError: Error, Equatable, CustomStringConvertible {
        case invalidName(String)
        case duplicateName(String)
        case notFound(String)
        case randomFailure
        case corruptStore(String)

        public var description: String {
            switch self {
            case .invalidName(let n): "invalid token name '\(n)': use 1–64 characters from A–Z a–z 0–9 . _ -"
            case .duplicateName(let n): "a token named '\(n)' already exists (revoke it first)"
            case .notFound(let n): "no token named '\(n)'"
            case .randomFailure: "could not generate random bytes"
            case .corruptStore(let why): "token store is unreadable: \(why)"
            }
        }
    }

    public static let tokenPrefix = "vct_"

    struct Record: Codable, Equatable {
        var name: String
        /// Lower-case hex SHA-256 of the full token string (including the prefix).
        var sha256: String
        var readOnly: Bool
        var created: Date
    }

    struct FileFormat: Codable {
        var version: Int
        var tokens: [Record]
    }

    public nonisolated let fileURL: URL
    private var records: [Record]
    private let now: @Sendable () -> Date
    private let fingerprintProvider: @Sendable () -> String?
    private var lastUsed: [String: Date] = [:]

    /// Loads the store at `fileURL` (a missing file is an empty store).
    /// - Parameter certificateFingerprint: answers `certificateFingerprint()` (e.g.
    ///   `{ TLSIdentityLoader.fingerprint(pemCertificateAt: path) }`); the store itself knows nothing about TLS.
    public init(fileURL: URL, certificateFingerprint: @escaping @Sendable () -> String? = { nil },
                now: @escaping @Sendable () -> Date = Date.init) throws {
        self.fileURL = fileURL
        self.now = now
        self.fingerprintProvider = certificateFingerprint
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                records = try VChargeJSON.decoder().decode(FileFormat.self, from: data).tokens
            } catch {
                throw TokenError.corruptStore("\(error)")
            }
        } else {
            records = []
        }
    }

    /// Creates a token and returns the plaintext secret. It cannot be retrieved again.
    public func create(name: String, readOnly: Bool) throws -> String {
        guard Self.isValidName(name) else { throw TokenError.invalidName(name) }
        guard !records.contains(where: { $0.name == name }) else { throw TokenError.duplicateName(name) }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw TokenError.randomFailure }
        let token = Self.tokenPrefix + Self.base64url(Data(bytes))
        let record = Record(name: name, sha256: Self.hexDigest(token), readOnly: readOnly, created: now())
        records.append(record)
        do { try save() } catch { records.removeLast(); throw error }
        return token
    }

    /// Token metadata, never secrets or hashes.
    public func list() -> [TokenInfo] {
        records.map { TokenInfo(name: $0.name, readOnly: $0.readOnly, created: $0.created, lastUsed: lastUsed[$0.name]) }
    }

    /// SHA-256 fingerprint of the API's TLS certificate, from the provider given at init.
    public func certificateFingerprint() -> String? { fingerprintProvider() }

    public func revoke(name: String) throws {
        guard let i = records.firstIndex(where: { $0.name == name }) else { throw TokenError.notFound(name) }
        let removed = records.remove(at: i)
        do { try save() } catch { records.insert(removed, at: i); throw error }
        lastUsed[name] = nil
    }

    /// Returns the token's metadata when `token` matches a stored hash. Every stored hash is compared
    /// in constant time (no early exit), so timing reveals neither which token matched nor how much.
    public func verify(_ token: String) -> TokenInfo? {
        guard let match = record(for: token) else { return nil }
        let used = now()
        lastUsed[match.name] = used
        return TokenInfo(name: match.name, readOnly: match.readOnly, created: match.created, lastUsed: used)
    }

    /// True while `token` is still stored (not revoked). Unlike `verify`, it does not update "last used";
    /// long-lived connections (`GET /v1/events`) call it periodically.
    public func isValid(_ token: String) -> Bool { record(for: token) != nil }

    private func record(for token: String) -> Record? {
        let presented = Array(SHA256.hash(data: Data(token.utf8)))
        var match: Record?
        for r in records {
            guard let stored = Self.bytes(fromHex: r.sha256), stored.count == presented.count else { continue }
            var diff: UInt8 = 0
            for k in 0..<stored.count { diff |= stored[k] ^ presented[k] }
            if diff == 0 && match == nil { match = r }
        }
        return match
    }

    // MARK: - Persistence

    private func save() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try VChargeJSON.encoder(pretty: true).encode(FileFormat(version: 1, tokens: records))
        // Write a 0600 temp file in the same directory, then rename over the target (atomic, never world-readable).
        let tmp = dir.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // createFile honours the umask; enforce the mode explicitly.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        guard rename(tmp.path, fileURL.path) == 0 else {
            let err = errno
            try? FileManager.default.removeItem(at: tmp)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    // MARK: - Helpers

    static func isValidName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) && name.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 46 || $0 == 95 || $0 == 45
        }
    }

    static func hexDigest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func bytes(fromHex hex: String) -> [UInt8]? {
        let u = Array(hex.utf8)
        guard u.count % 2 == 0 else { return nil }
        var out = [UInt8](); out.reserveCapacity(u.count / 2)
        func nib(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 97...102: c - 87
            case 65...70: c - 55
            default: nil
            }
        }
        var i = 0
        while i < u.count {
            guard let hi = nib(u[i]), let lo = nib(u[i + 1]) else { return nil }
            out.append(hi << 4 | lo); i += 2
        }
        return out
    }
}
