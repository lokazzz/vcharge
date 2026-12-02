import Foundation
import Security
import Testing
@testable import VibeChargeCore
@testable import VibeChargeHTTP

/// Accepts exactly one server certificate, identified by its SHA-256 fingerprint (certificate pinning).
private final class PinningDelegate: NSObject, URLSessionDelegate, Sendable {
    let fingerprint: String
    init(fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let fp = TLSIdentityLoader.fingerprint(certificateDER: SecCertificateCopyData(leaf) as Data)
        return fp == fingerprint ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }
}

private let openssl = "/usr/bin/openssl"

private var scriptURL: URL {
    // Tests/VibeChargeHTTPTests/TLSTests.swift → repo root.
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/api/make-tls-identity.sh")
}

/// SecPKCS12Import only stays in memory on macOS 15+; on older systems it would touch the default keychain.
private var tlsTestAvailable: Bool {
    guard FileManager.default.isExecutableFile(atPath: openssl),
          FileManager.default.fileExists(atPath: scriptURL.path) else { return false }
    if #available(macOS 15.0, *) { return true }
    return false
}

@Suite("TLS")
struct TLSTests {
    /// Runs docs/api/make-tls-identity.sh in a temp dir; returns the identity source and the printed fingerprint.
    private func makeIdentity(in dir: URL) throws -> (HTTPAPIConfiguration.TLSIdentitySource, String) {
        let out = dir.appendingPathComponent("tls")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path, out.path, "studio-mac.local"]
        p.environment = ["PATH": "/usr/bin:/bin", "VCHARGE_API_TLS_PASSPHRASE": "test-passphrase-placeholder"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        let fp = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let p12 = out.appendingPathComponent("api.p12")
        let mode = (try FileManager.default.attributesOfItem(atPath: p12.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
        return (.init(pkcs12Path: p12.path, passphrase: "test-passphrase-placeholder"), fp)
    }

    @Test(.enabled(if: tlsTestAvailable, "needs /usr/bin/openssl and macOS 15+ (in-memory PKCS#12 import)"))
    func servesOverTLSWithPinnedSelfSignedCertificate() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let (source, fingerprint) = try makeIdentity(in: dir)
        #expect(fingerprint.count == 95, "32 bytes as colon-separated hex")

        let identity = try TLSIdentityLoader.load(source)
        #expect(TLSIdentityLoader.fingerprint(of: identity) == fingerprint)
        let pem = URL(fileURLWithPath: source.pkcs12Path).deletingLastPathComponent().appendingPathComponent("api-cert.pem")
        #expect(TLSIdentityLoader.fingerprint(pemCertificateAt: pem.path) == fingerprint)

        let s = try await startServer { $0.tls = source }
        defer { s.stop() }

        let session = URLSession(configuration: .ephemeral, delegate: PinningDelegate(fingerprint: fingerprint), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let r = try await call(s, "GET", "/v1/state", token: s.reader, session: session, scheme: "https")
        #expect(r.status == 200)
        #expect(r.text == "{\"schema\":1,\"state\":\"sailing\"}\n")

        // A plain-HTTP client cannot talk to the TLS listener.
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("GET /v1/state HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(s.reader)\r\n\r\n")
        let plain = await c.read(timeout: .seconds(3)).text
        #expect(statusLine(plain) == nil)
        #expect(s.daemon.callCount == 1)
    }

    @Test(.enabled(if: tlsTestAvailable, "needs /usr/bin/openssl and macOS 15+ (in-memory PKCS#12 import)"))
    func wrongPassphraseFailsClearly() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var (source, _) = try makeIdentity(in: dir)
        source.passphrase = "wrong"
        #expect(throws: HTTPAPIError.self) { try TLSIdentityLoader.load(source) }
        let tokens = try TokenStore(fileURL: dir.appendingPathComponent("t.json"))
        let server = HTTPAPIServer(configuration: HTTPAPIConfiguration(bind: .loopback, port: 0, tls: source), tokens: tokens,
                                   handler: FakeDaemon().handler)
        await #expect(throws: HTTPAPIError.self) { try await server.start() }
        #expect(server.boundPort == nil)
    }

    @Test func missingIdentityFileFails() {
        let source = HTTPAPIConfiguration.TLSIdentitySource(pkcs12Path: "/nonexistent/example/api.p12", passphrase: "x")
        #expect(throws: HTTPAPIError.self) { try TLSIdentityLoader.load(source) }
    }
}
