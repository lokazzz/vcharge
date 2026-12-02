import Foundation
import Testing
@testable import VibeChargeCore
@testable import VibeChargeHTTP

@Suite("HTTP API server (loopback)")
struct ServerTests {
    @Test func everyRouteReachesTheDaemonWithTokenCaller() async throws {
        let s = try await startServer(); defer { s.stop() }
        for (method, target, body, expected) in RouterTests.table {
            let r = try await call(s, method, target, token: s.admin, body: body.isEmpty ? nil : body)
            #expect((200...201).contains(r.status), "\(method) \(target) → \(r.status) \(r.text)")
            let (got, caller) = try #require(s.daemon.lastCall)
            #expect(got == expected, "\(method) \(target)")
            #expect(caller == CallerInfo(uid: UInt32.max, userName: "token:admin-test", isAdmin: true, sshClient: "http:127.0.0.1"))
        }
        #expect(s.daemon.callCount == RouterTests.table.count)
    }

    @Test func responseBodiesUseTheCLISchema() async throws {
        let s = try await startServer(); defer { s.stop() }

        let status = try await call(s, "GET", "/v1/status", token: s.reader)
        #expect(status.status == 200)
        #expect(status.header("Content-Type") == "application/json; charset=utf-8")
        #expect(try VChargeJSON.decoder().decode(StatusSnapshot.self, from: status.body) == sampleStatus())

        let state = try await call(s, "GET", "/v1/state", token: s.reader)
        #expect(state.text == "{\"schema\":1,\"state\":\"sailing\"}\n")

        let health = try await call(s, "GET", "/v1/health", token: s.reader).json()
        #expect(health["state"] as? String == "sailing")
        #expect((health["health"] as? [String: Any])?["cycles"] as? Int == 412)
        #expect(health["designCapacitymAh"] as? Int == 8_693)
        #expect(health["battery"] == nil, "health is a subset of status")

        let ok = try await call(s, "POST", "/v1/actions/pause", token: s.admin)
        #expect(ok.text == "{\"message\":\"done\",\"ok\":true}\n")

        let entry = try await call(s, "GET", "/v1/config/limit", token: s.reader).json()
        #expect(entry["key"] as? String == "limit" && entry["value"] as? Int == 80)

        let created = try await call(s, "POST", "/v1/schedule", token: s.admin,
                                     body: #"{"action":"calibrate","start":"2026-12-03T07:00:00Z","recurrence":"monthly"}"#)
        #expect(created.status == 201)

        let pretty = try await call(s, "GET", "/v1/state?pretty=1", token: s.reader)
        #expect(pretty.text.contains("\n  \"schema\""))
    }

    @Test func authenticationIsRequiredEverywhere() async throws {
        let s = try await startServer(); defer { s.stop() }
        for target in ["/v1/status", "/v1/config", "/v1/nope", "/v1/events"] {
            let r = try await call(s, "GET", target, token: nil)
            #expect(r.status == 401, "\(target)")
            #expect(r.header("WWW-Authenticate") == "Bearer realm=\"vcharge\"")
            let err = try #require(r.json()["error"] as? [String: Any])
            #expect(err["code"] as? Int == 4 && err["name"] as? String == "permissionDenied")
        }
        #expect(try await call(s, "GET", "/v1/status", token: "vct_notavalidtoken").status == 401)
        #expect(try await call(s, "GET", "/v1/status", token: s.admin + "x").status == 401)

        var basic = URLRequest(url: s.base.appendingPathComponent("v1/status"))
        basic.setValue("Basic \(s.admin)", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await testSession.data(for: basic)
        #expect((resp as? HTTPURLResponse)?.statusCode == 401)
        #expect(s.daemon.callCount == 0, "nothing reaches the daemon without a valid token")
    }

    @Test func revokedTokenStopsWorking() async throws {
        let s = try await startServer(); defer { s.stop() }
        #expect(try await call(s, "GET", "/v1/status", token: s.admin).status == 200)
        try await s.tokens.revoke(name: "admin-test")
        #expect(try await call(s, "GET", "/v1/status", token: s.admin).status == 401)
    }

    @Test func readOnlyTokensMayOnlyGET() async throws {
        let s = try await startServer(); defer { s.stop() }
        let put = try await call(s, "PUT", "/v1/config/limit", token: s.reader, body: "{\"value\":60}")
        #expect(put.status == 403)
        #expect((try put.json()["error"] as? [String: Any])?["name"] as? String == "permissionDenied")
        #expect(try await call(s, "POST", "/v1/actions/pause", token: s.reader).status == 403)
        #expect(try await call(s, "DELETE", "/v1/schedule/t1", token: s.reader).status == 403)
        #expect(s.daemon.callCount == 0)

        #expect(try await call(s, "GET", "/v1/config/limit", token: s.reader).status == 200)
        let caller = try #require(s.daemon.lastCall?.1)
        #expect(caller.userName == "token:homeassistant" && caller.isAdmin == false && caller.uid == UInt32.max)
    }

    @Test(arguments: [
        (VChargeExitCode.usage, 400), (.permissionDenied, 403), (.unsupported, 501), (.preconditionFailed, 409),
        (.locked, 423), (.daemonUnreachable, 503), (.failure, 500),
    ])
    func daemonFailuresMapToHTTPStatuses(_ code: VChargeExitCode, _ http: Int) async throws {
        let daemon = FakeDaemon { _ in .failure(DaemonFailure(code, "nope: \(code)")) }
        let s = try await startServer(daemon: daemon); defer { s.stop() }
        let r = try await call(s, "POST", "/v1/actions/discharge", token: s.admin, body: "{\"to\":60}")
        #expect(r.status == http)
        let err = try #require(r.json()["error"] as? [String: Any])
        #expect(err["code"] as? Int == Int(code.rawValue))
        #expect(err["name"] as? String == "\(code)")
        #expect(err["message"] as? String == "nope: \(code)")
    }

    @Test func notFoundAndMethodNotAllowed() async throws {
        let s = try await startServer(); defer { s.stop() }
        #expect(try await call(s, "GET", "/v1/nope", token: s.admin).status == 404)
        #expect(try await call(s, "GET", "/v2/status", token: s.admin).status == 404)
        let r = try await call(s, "DELETE", "/v1/status", token: s.admin)
        #expect(r.status == 405)
        #expect(r.header("Allow") == "GET")
        #expect(try await call(s, "PUT", "/v1/config/limit", token: s.admin, body: "nope").status == 400)
    }

    @Test func rateLimitPerToken() async throws {
        let s = try await startServer({ $0.rateLimit = .init(requestsPerSecond: 0.2, burst: 3) }); defer { s.stop() }
        var statuses: [Int] = []
        for _ in 0..<5 { statuses.append(try await call(s, "GET", "/v1/state", token: s.admin).status) }
        #expect(statuses == [200, 200, 200, 429, 429])
        let limited = try await call(s, "GET", "/v1/state", token: s.admin)
        #expect(limited.header("Retry-After").flatMap(Int.init).map { $0 >= 1 } == true)
        #expect(try await call(s, "GET", "/v1/state", token: s.reader).status == 200, "other tokens have their own bucket")
    }

    @Test func failedAuthenticationIsRateLimitedPerAddress() async throws {
        let s = try await startServer({ $0.rateLimit = .init(requestsPerSecond: 0.2, burst: 2) }); defer { s.stop() }
        var statuses: [Int] = []
        for _ in 0..<3 { statuses.append(try await call(s, "GET", "/v1/state", token: "vct_guess").status) }
        #expect(statuses == [401, 401, 429])
    }

    // MARK: Raw protocol behaviour

    @Test func malformedRequestGets400AndClose() async throws {
        let s = try await startServer(); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("THIS IS NOT HTTP\r\n\r\n")
        let (text, closed) = await c.read()
        #expect(statusLine(text) == 400)
        #expect(text.contains("Connection: close"))
        #expect(text.contains("\"name\":\"usage\""))
        #expect(closed)
    }

    @Test func oversizedBodyGets413() async throws {
        let s = try await startServer(); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("PUT /v1/config/limit HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(s.admin)\r\nContent-Length: 70000\r\n\r\n")
        try await c.send(Data(repeating: 0x61, count: 8_192))
        let (text, closed) = await c.read()
        #expect(statusLine(text) == 413)
        #expect(closed)
        #expect(s.daemon.callCount == 0)
    }

    @Test func bodyAtTheLimitIsAccepted() async throws {
        let s = try await startServer({ $0.maxBodyBytes = 1024 }); defer { s.stop() }
        let padding = String(repeating: " ", count: 1024 - 12)
        let body = "{\"value\":60}" + padding
        #expect(body.utf8.count == 1024)
        #expect(try await call(s, "PUT", "/v1/config/limit", token: s.admin, body: body).status == 200)
        #expect(try await call(s, "PUT", "/v1/config/limit", token: s.admin, body: body + " ").status == 413)
    }

    @Test func chunkedBodiesAreRejected() async throws {
        let s = try await startServer(); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("POST /v1/actions/pause HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        #expect(statusLine(await c.read().text) == 501)
    }

    @Test func keepAliveServesSeveralRequestsThenHonoursClose() async throws {
        let s = try await startServer(); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        let auth = "Authorization: Bearer \(s.admin)\r\n"
        try await c.send("GET /v1/state HTTP/1.1\r\nHost: x\r\n\(auth)\r\n")
        let first = await c.readResponse()
        #expect(statusLine(first) == 200 && first.contains("Connection: keep-alive") && first.hasSuffix("\"sailing\"}\n"))
        try await c.send("POST /v1/actions/pause HTTP/1.1\r\nHost: x\r\n\(auth)Content-Length: 2\r\n\r\n{}")
        let second = await c.readResponse()
        #expect(statusLine(second) == 200 && second.contains("\"ok\":true"))
        try await c.send("GET /v1/state HTTP/1.1\r\nHost: x\r\n\(auth)Connection: close\r\n\r\n")
        let (third, closed) = await c.read()
        #expect(statusLine(third) == 200 && third.contains("Connection: close"))
        #expect(closed)
    }

    @Test func expectContinueIsAnswered() async throws {
        let s = try await startServer(); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("PUT /v1/config/limit HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(s.admin)\r\nContent-Length: 12\r\nExpect: 100-continue\r\n\r\n")
        let interim = await c.read { $0.contains("\r\n\r\n") }.text
        #expect(interim.hasPrefix("HTTP/1.1 100 Continue"))
        try await c.send("{\"value\":60}")
        #expect(statusLine(await c.readResponse()) == 200)
    }

    @Test func incompleteRequestTimesOut() async throws {
        let s = try await startServer({ $0.requestTimeout = .milliseconds(300) }); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("GET /v1/status HTTP/1.1\r\nHost: x\r\n")
        let clock = ContinuousClock(), start = clock.now
        let (_, closed) = await c.read(timeout: .seconds(5))
        #expect(closed)
        #expect(clock.now - start < .seconds(3))
    }

    @Test func idleKeepAliveConnectionIsClosed() async throws {
        let s = try await startServer({ $0.requestTimeout = .milliseconds(300) }); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        let (_, closed) = await c.read(timeout: .seconds(5))
        #expect(closed)
    }

    // MARK: Server-Sent Events

    @Test func eventsStreamFollowsInjectedStatusStream() async throws {
        let (stream, feed) = AsyncStream<StatusSnapshot>.makeStream()
        let s = try await startServer(statusStream: { stream }); defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(s.reader)\r\nAccept: text/event-stream\r\n\r\n")
        let first = await c.read { $0.contains("\n\n") && $0.contains("event: status") }.text
        #expect(statusLine(first) == 200)
        #expect(first.contains("Content-Type: text/event-stream"))
        #expect(first.contains("\"state\":\"sailing\""))

        feed.yield(sampleStatus(uptime: 999))              // only uptime differs → no event
        feed.yield(sampleStatus(state: .charging, percent: 60))
        let next = await c.read { $0.contains("\"state\":\"charging\"") }.text
        #expect(next.contains("event: status\ndata: {"))
        #expect(!next.contains("\"uptimeSec\":999"))
        let dataLine = try #require(next.split(separator: "\n").first { $0.hasPrefix("data: ") })
        let snapshot = try VChargeJSON.decoder().decode(StatusSnapshot.self, from: Data(dataLine.dropFirst(6).utf8))
        #expect(snapshot.battery.percent == 60)
    }

    @Test func eventsStreamPollsAndSendsKeepalives() async throws {
        let daemon = FakeDaemon()
        let s = try await startServer({
            $0.eventsPollInterval = .milliseconds(50)
            $0.eventsKeepaliveInterval = .milliseconds(150)
        }, daemon: daemon)
        defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(s.reader)\r\n\r\n")
        let first = await c.read { $0.contains("\"state\":\"sailing\"") && $0.hasSuffix("\n\n") }.text
        #expect(first.contains("event: status"))
        daemon.respond { r in r == .status ? .status(sampleStatus(state: .discharging)) : .ok(message: nil) }
        let later = await c.read { $0.contains("\"state\":\"discharging\"") && $0.contains(": keepalive\n\n") }.text
        #expect(later.contains("discharging") && later.contains(": keepalive"))
        daemon.respond { _ in .failure(DaemonFailure(.daemonUnreachable, "daemon down")) }
        let err = await c.read { $0.contains("event: error") }.text
        #expect(err.contains("\"name\":\"daemonUnreachable\""))
        let caller = try #require(daemon.lastCall?.1)
        #expect(caller.userName == "token:homeassistant")
    }

    @Test func revokingTheTokenEndsItsEventStream() async throws {
        let s = try await startServer({
            $0.eventsPollInterval = .milliseconds(50)
            $0.eventsKeepaliveInterval = .milliseconds(50)
        })
        defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(s.reader)\r\n\r\n")
        _ = await c.read { $0.contains("event: status") }
        try await s.tokens.revoke(name: "homeassistant")
        let (text, closed) = await c.read(timeout: .seconds(5))
        #expect(closed)
        #expect(text.contains("\"message\":\"token revoked\""))
        let adminValid = await s.tokens.isValid(s.admin), readerValid = await s.tokens.isValid(s.reader)
        #expect(adminValid && !readerValid)
    }

    @Test func stopClosesEventStreams() async throws {
        let s = try await startServer({ $0.eventsPollInterval = .milliseconds(50) })
        defer { s.stop() }
        let c = try await RawClient(port: s.port); defer { c.close() }
        try await c.send("GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(s.reader)\r\n\r\n")
        _ = await c.read { $0.contains("event: status") }
        s.server.stop()
        let (_, closed) = await c.read(timeout: .seconds(5))
        #expect(closed)
        #expect(s.server.boundPort == nil)
    }

    // MARK: Binding

    @Test func nonLoopbackWithoutTLSIsRefused() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tokens = try TokenStore(fileURL: dir.appendingPathComponent("t.json"))
        let server = HTTPAPIServer(configuration: HTTPAPIConfiguration(bind: .any, port: 0), tokens: tokens, handler: FakeDaemon().handler)
        await #expect(throws: HTTPAPIError.tlsRequiredForNonLoopback) { try await server.start() }
        #expect(server.boundPort == nil)
        #expect("\(HTTPAPIError.tlsRequiredForNonLoopback)".contains("TLS"))
    }

    @Test func bindsLoopbackOnly() async throws {
        let s = try await startServer(); defer { s.stop() }
        #expect(s.port != 0)
        await #expect(throws: HTTPAPIError.alreadyStarted) { try await s.server.start() }

        // The listening socket is bound to 127.0.0.1, not the wildcard address.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-a", "-p", "\(ProcessInfo.processInfo.processIdentifier)", "-iTCP:\(s.port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }  // lsof unavailable: skip this part
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(out.contains("127.0.0.1:\(s.port)"), "\(out)")
        #expect(!out.contains("*:\(s.port)"), "\(out)")
    }

    @Test func portInUseFailsToStart() async throws {
        let s = try await startServer(); defer { s.stop() }
        let other = HTTPAPIServer(configuration: HTTPAPIConfiguration(bind: .loopback, port: s.port), tokens: s.tokens,
                                  handler: FakeDaemon().handler)
        defer { other.stop() }
        await #expect(throws: HTTPAPIError.self) { try await other.start() }
        #expect(other.boundPort == nil)
        #expect(try await call(s, "GET", "/v1/state", token: s.reader).status == 200, "first server unaffected")
    }

    @Test func readOnlyWritesCountTowardsTheRateLimit() async throws {
        let s = try await startServer({ $0.rateLimit = .init(requestsPerSecond: 0.2, burst: 2) }); defer { s.stop() }
        var statuses: [Int] = []
        for _ in 0..<3 { statuses.append(try await call(s, "POST", "/v1/actions/pause", token: s.reader).status) }
        #expect(statuses == [403, 403, 429])
    }

    @Test func configurationFromSettings() {
        var settings = Settings()
        settings.apiPort = 9000
        let c = HTTPAPIConfiguration(settings: settings, tls: nil)
        #expect(c.bind == .loopback && c.port == 9000)
        #expect(c.rateLimit == .init(requestsPerSecond: 10, burst: 20))
        #expect(c.maxBodyBytes == 64 * 1024)
        let env = ["VCHARGE_API_TLS_P12": "/tmp/example/api.p12", "VCHARGE_API_TLS_PASSPHRASE": "placeholder"]
        #expect(HTTPAPIConfiguration.TLSIdentitySource.fromEnvironment(env) == .init(pkcs12Path: "/tmp/example/api.p12", passphrase: "placeholder"))
        #expect(HTTPAPIConfiguration.TLSIdentitySource.fromEnvironment([:]) == nil)
    }
}
