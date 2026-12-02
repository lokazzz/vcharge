import CryptoKit
import Foundation
import Network
import Security
import VibeChargeCore

/// Configuration of the local HTTP API (PID §6.8).
public struct HTTPAPIConfiguration: Sendable {
    /// Where the TLS identity (certificate + private key) comes from.
    public struct TLSIdentitySource: Sendable, Equatable {
        /// PKCS#12 file (e.g. produced by `docs/api/make-tls-identity.sh`).
        public var pkcs12Path: String
        /// Passphrase of the PKCS#12 file. Supply it from the environment or a root-only file, never a committed config.
        public var passphrase: String

        public init(pkcs12Path: String, passphrase: String) {
            self.pkcs12Path = pkcs12Path; self.passphrase = passphrase
        }

        /// Environment variables read by `fromEnvironment()`.
        public static let pathVariable = "VCHARGE_API_TLS_P12"
        public static let passphraseVariable = "VCHARGE_API_TLS_PASSPHRASE"

        /// `VCHARGE_API_TLS_P12` + `VCHARGE_API_TLS_PASSPHRASE`, when both are set.
        public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> TLSIdentitySource? {
            guard let path = env[pathVariable], !path.isEmpty, let pass = env[passphraseVariable] else { return nil }
            return TLSIdentitySource(pkcs12Path: path, passphrase: pass)
        }
    }

    /// Token-bucket rate limit applied per token (and per client address for failed authentication).
    public struct RateLimit: Sendable, Equatable {
        public var requestsPerSecond: Double
        public var burst: Int
        public init(requestsPerSecond: Double = 10, burst: Int = 20) {
            self.requestsPerSecond = requestsPerSecond; self.burst = burst
        }
    }

    public var bind: APIBind
    /// TCP port; 0 picks an ephemeral port (see `HTTPAPIServer.boundPort`).
    public var port: UInt16
    /// Required when `bind` is not loopback.
    public var tls: TLSIdentitySource?
    public var maxBodyBytes: Int
    public var maxHeadBytes: Int
    /// Time allowed to receive a complete request (also the idle keep-alive timeout).
    public var requestTimeout: Duration
    public var rateLimit: RateLimit
    /// Polling interval for `GET /v1/events` when no status stream is injected.
    public var eventsPollInterval: Duration
    /// Interval of `: keepalive` comments on `GET /v1/events`.
    public var eventsKeepaliveInterval: Duration
    /// Concurrent connection cap; further connections are refused.
    public var maxConnections: Int

    public init(bind: APIBind = .loopback, port: UInt16 = 8737, tls: TLSIdentitySource? = nil,
                maxBodyBytes: Int = 64 * 1024, maxHeadBytes: Int = 16 * 1024, requestTimeout: Duration = .seconds(30),
                rateLimit: RateLimit = RateLimit(), eventsPollInterval: Duration = .seconds(5),
                eventsKeepaliveInterval: Duration = .seconds(15), maxConnections: Int = 64) {
        self.bind = bind; self.port = port; self.tls = tls
        self.maxBodyBytes = maxBodyBytes; self.maxHeadBytes = maxHeadBytes; self.requestTimeout = requestTimeout
        self.rateLimit = rateLimit; self.eventsPollInterval = eventsPollInterval
        self.eventsKeepaliveInterval = eventsKeepaliveInterval; self.maxConnections = maxConnections
    }

    /// Bind and port from the daemon settings (`api.bind`, `api.port`).
    public init(settings: Settings, tls: TLSIdentitySource?) {
        self.init(bind: settings.apiBind, port: UInt16(clamping: settings.apiPort), tls: tls)
    }
}

public enum HTTPAPIError: Error, Equatable, CustomStringConvertible {
    /// PID §6.8: TLS is mandatory off-loopback.
    case tlsRequiredForNonLoopback
    case tlsIdentity(String)
    case listenerFailed(String)
    case alreadyStarted

    public var description: String {
        switch self {
        case .tlsRequiredForNonLoopback:
            "refusing to serve the HTTP API on 0.0.0.0 without TLS: configure a TLS identity (vcharge api cert) or bind to 127.0.0.1"
        case .tlsIdentity(let why): "cannot load the TLS identity: \(why)"
        case .listenerFailed(let why): "cannot start the HTTP API listener: \(why)"
        case .alreadyStarted: "the HTTP API server is already running"
        }
    }
}

/// Loads a PKCS#12 identity for Network.framework.
public enum TLSIdentityLoader {
    /// Imports the identity. On macOS 15+ it stays in process memory; on macOS 13–14 `SecPKCS12Import`
    /// also adds it to the default keychain (the System keychain for the root daemon).
    public static func load(_ source: HTTPAPIConfiguration.TLSIdentitySource) throws -> SecIdentity {
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: source.pkcs12Path)) } catch {
            throw HTTPAPIError.tlsIdentity("cannot read \(URL(fileURLWithPath: source.pkcs12Path).lastPathComponent)")
        }
        var options: [String: Any] = [kSecImportExportPassphrase as String: source.passphrase]
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            let text = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            throw HTTPAPIError.tlsIdentity(text)
        }
        guard let array = items as? [[String: Any]], let first = array.first,
              let raw = first[kSecImportItemIdentity as String] else {
            throw HTTPAPIError.tlsIdentity("the PKCS#12 file contains no identity")
        }
        return raw as! SecIdentity
    }

    /// SHA-256 fingerprint (upper-case hex, colon-separated) of the identity's certificate, for pinning.
    public static func fingerprint(of identity: SecIdentity) -> String? {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { return nil }
        return fingerprint(certificateDER: SecCertificateCopyData(cert) as Data)
    }

    /// Fingerprint of the first certificate in a PEM file (e.g. `api-cert.pem` from make-tls-identity.sh).
    public static func fingerprint(pemCertificateAt path: String) -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let begin = text.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = text.range(of: "-----END CERTIFICATE-----", range: begin.upperBound..<text.endIndex),
              let der = Data(base64Encoded: String(text[begin.upperBound..<end.lowerBound]), options: .ignoreUnknownCharacters),
              SecCertificateCreateWithData(nil, der as CFData) != nil else { return nil }
        return fingerprint(certificateDER: der)
    }

    public static func fingerprint(certificateDER: Data) -> String {
        SHA256Hex.colonSeparated(certificateDER)
    }

    static func tlsOptions(identity: SecIdentity) throws -> NWProtocolTLS.Options {
        guard let secIdentity = sec_identity_create(identity) else { throw HTTPAPIError.tlsIdentity("sec_identity_create failed") }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        return tls
    }
}

enum SHA256Hex {
    static func colonSeparated(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
