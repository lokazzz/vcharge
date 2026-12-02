import Foundation
import Testing
@testable import VibeChargeCore
@testable import VibeChargeHTTP

private func parse(_ text: String, maxBody: Int = 64 * 1024) -> HTTPParseResult {
    HTTPRequestParser.parse(Array(text.utf8), maxBodyBytes: maxBody)
}

private func request(_ text: String) throws -> HTTPRequest {
    guard case .complete(let r, _) = parse(text) else { Issue.record("not complete: \(parse(text))"); throw CancellationError() }
    return r
}

private func req(_ method: String, _ target: String, body: String = "") -> HTTPRequest {
    let text = "\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    guard case .complete(let r, _) = HTTPRequestParser.parse(Array(text.utf8)) else { fatalError("bad fixture") }
    return r
}

@Suite("HTTP/1.1 request parser")
struct ParserTests {
    @Test func parsesRequestLineHeadersAndBody() throws {
        let r = try request("PUT /v1/config/limit?pretty=1&x=a%20b HTTP/1.1\r\nhOsT: 127.0.0.1\r\ncontent-LENGTH: 13\r\nX-A: 1\r\n\r\n{\"value\":60}\n")
        #expect(r.method == "PUT")
        #expect(r.pathSegments == ["v1", "config", "limit"])
        #expect(r.query == ["pretty": "1", "x": "a b"])
        #expect(r.headers["host"] == "127.0.0.1")
        #expect(r.headers["Content-Length"] == "13")
        #expect(String(decoding: r.body, as: UTF8.self) == "{\"value\":60}\n")
        #expect(r.keepAlive)
    }

    @Test func percentDecodesPathSegments() throws {
        let r = try request("GET /v1/schedule/a%2Fb HTTP/1.1\r\n\r\n")
        #expect(r.pathSegments == ["v1", "schedule", "a/b"])
    }

    @Test func keepAliveRules() throws {
        #expect(try request("GET / HTTP/1.1\r\nConnection: close\r\n\r\n").keepAlive == false)
        #expect(try request("GET / HTTP/1.0\r\n\r\n").keepAlive == false)
        #expect(try request("GET / HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n").keepAlive == true)
    }

    @Test func incompleteInputNeedsMore() {
        #expect(parse("GET /v1/status HTTP/1.1\r\nHost: x\r\n") == .needMore(expectsContinue: false))
        #expect(parse("POST /v1/actions/pause HTTP/1.1\r\nContent-Length: 5\r\n\r\n{}") == .needMore(expectsContinue: false))
        #expect(parse("POST /x HTTP/1.1\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n") == .needMore(expectsContinue: true))
    }

    @Test func consumedCountAllowsPipelining() {
        let two = "GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\n"
        guard case .complete(let r, let n) = parse(two) else { Issue.record("expected complete"); return }
        #expect(r.pathSegments == ["a"])
        guard case .complete(let r2, _) = HTTPRequestParser.parse(Array(Array(two.utf8)[n...])) else { Issue.record("second"); return }
        #expect(r2.pathSegments == ["b"])
    }

    @Test(arguments: [
        "GARBAGE\r\n\r\n",
        "GET /v1/status\r\n\r\n",
        "get /v1/status HTTP/1.1\r\n\r\n",
        "GET v1/status HTTP/1.1\r\n\r\n",
        "GET /v1/status FTP/1.1\r\n\r\n",
        "GET /v1/status HTTP/1.1\r\nNo colon here\r\n\r\n",
        "GET /v1/status HTTP/1.1\r\nBad Name: x\r\n\r\n",
        "GET /v1/status HTTP/1.1\r\nA: b\r\n folded\r\n\r\n",
        "GET /v1/status HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
        "GET /v1/status HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n",
        "GET /v1/status HTTP/1.1\r\nA: b\u{1}c\r\n\r\n",
        "GET /v1/status HTTP/1.1\nA: b\r\n\r\n",
        "GET /v1/%zz HTTP/1.1\r\n\r\n",
    ])
    func malformedIs400(_ text: String) {
        guard case .failure(let e) = parse(text) else { Issue.record("accepted: \(text.debugDescription)"); return }
        #expect(e.status == 400)
    }

    @Test func otherRejections() {
        #expect(parse("GET / HTTP/2.0\r\n\r\n") == .failure(.unsupportedVersion))
        #expect(parse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n") == .failure(.unsupportedTransferEncoding))
        #expect(parse("POST / HTTP/1.1\r\nContent-Length: 70000\r\n\r\n") == .failure(.bodyTooLarge(declared: 70_000)))
        let huge = "GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 20_000)
        #expect(parse(huge) == .failure(.headersTooLarge))
        #expect(HTTPParseError.bodyTooLarge(declared: 1).status == 413)
        #expect(HTTPParseError.headersTooLarge.status == 431)
    }
}

@Suite("Routing (HTTP → DaemonRequest)")
struct RouterTests {
    static let table: [(String, String, String, DaemonRequest)] = [
        ("GET", "/v1/status", "", .status),
        ("GET", "/v1/state", "", .status),
        ("GET", "/v1/health", "", .status),
        ("GET", "/v1/config", "", .configList),
        ("GET", "/v1/config/limit", "", .configGet(key: "limit")),
        ("PUT", "/v1/config/limit", "{\"value\":60}", .configSet(key: "limit", value: "60")),
        ("PUT", "/v1/config/sailing.enabled", "{\"value\":true}", .configSet(key: "sailing.enabled", value: "on")),
        ("PUT", "/v1/config/sailing.interval", "{\"value\":1}", .configSet(key: "sailing.interval", value: "1")),
        ("PUT", "/v1/config/sailing.interval", "{\"value\":0}", .configSet(key: "sailing.interval", value: "0")),
        ("PUT", "/v1/config/led.mode", "{\"value\":\"always-off\"}", .configSet(key: "led.mode", value: "always-off")),
        ("PUT", "/v1/config/security.allowed-users", "{\"value\":[\"mac1\",\"mac2\"]}", .configSet(key: "security.allowed-users", value: "mac1,mac2")),
        ("DELETE", "/v1/config/limit", "", .configReset(key: "limit")),
        ("POST", "/v1/actions/pause", "", .pause),
        ("POST", "/v1/actions/resume", "{}", .resume),
        ("POST", "/v1/actions/discharge", "{\"to\":60}", .discharge(to: 60)),
        ("POST", "/v1/actions/discharge", "", .discharge(to: nil)),
        ("POST", "/v1/actions/discharge-stop", "", .stopDischarge),
        ("POST", "/v1/actions/topup", "", .topUp(start: true)),
        ("POST", "/v1/actions/topup-stop", "", .topUp(start: false)),
        ("POST", "/v1/actions/calibrate", "", .calibrate(start: true)),
        ("POST", "/v1/actions/calibrate-stop", "", .calibrate(start: false)),
        ("POST", "/v1/actions/sleep-prevent", "{\"seconds\":3600}", .preventSleep(seconds: 3600)),
        ("POST", "/v1/actions/sleep-prevent", "", .preventSleep(seconds: nil)),
        ("POST", "/v1/actions/sleep-allow", "", .allowSleep),
        ("POST", "/v1/actions/limit", "{\"percent\":80}", .setLimit(80)),
        ("POST", "/v1/actions/led", "{\"color\":\"green\"}", .setLED(.green)),
        ("POST", "/v1/actions/led", "{\"color\":\"orange-blink\"}", .setLED(.orangeBlink)),
        ("POST", "/v1/actions/led", "{\"color\":\"off\"}", .setLED(.off)),
        ("POST", "/v1/actions/led", "{\"color\":\"auto\"}", .setLED(nil)),
        ("GET", "/v1/schedule", "", .scheduleList),
        ("DELETE", "/v1/schedule/task-1", "", .scheduleRemove(id: "task-1")),
        ("POST", "/v1/schedule/task-1/enable", "", .scheduleSetActive(id: "task-1", active: true)),
        ("POST", "/v1/schedule/task-1/disable", "", .scheduleSetActive(id: "task-1", active: false)),
        ("POST", "/v1/schedule/task-1/run", "", .scheduleRun(id: "task-1")),
        ("GET", "/v1/schedule/history?limit=5", "", .scheduleHistory(limit: 5)),
        ("GET", "/v1/history?metric=temperature&since=7d", "", .history(metric: .temperature, sinceSeconds: 7 * 86_400, maxPoints: 500)),
        ("GET", "/v1/history", "", .history(metric: .level, sinceSeconds: 86_400, maxPoints: 500)),
        ("GET", "/v1/history?metric=temp&since=90&points=10", "", .history(metric: .temperature, sinceSeconds: 90, maxPoints: 10)),
        ("GET", "/v1/apps", "", .apps(threshold: nil, includeBackground: nil)),
        ("GET", "/v1/apps?threshold=high&include-background=true", "", .apps(threshold: .high, includeBackground: true)),
        ("GET", "/v1/log?limit=20", "", .events(limit: 20)),
        ("GET", "/v1/power-mode", "", .powerMode),
    ]

    @Test(arguments: table.indices)
    func routes(_ i: Int) {
        let (method, target, body, expected) = Self.table[i]
        let result = APIRouter.route(req(method, target, body: body))
        guard case .success(.daemon(let got, _)) = result else { Issue.record("\(method) \(target): \(result)"); return }
        #expect(got == expected, "\(method) \(target)")
    }

    @Test func eventsRoute() {
        #expect(APIRouter.route(req("GET", "/v1/events")) == .success(.events))
    }

    @Test func presentations() {
        #expect(APIRouter.route(req("GET", "/v1/state")) == .success(.daemon(.status, .state)))
        #expect(APIRouter.route(req("GET", "/v1/health")) == .success(.daemon(.status, .health)))
    }

    @Test func scheduleCreateAcceptsCLISpellingAndEncodedAction() throws {
        let cli = #"{"action":"set-limit","value":60,"start":"2026-12-03T07:00:00Z","recurrence":"weekdays"}"#
        guard case .success(.daemon(.scheduleAdd(let t), .created)) = APIRouter.route(req("POST", "/v1/schedule", body: cli)) else {
            Issue.record("not routed"); return
        }
        #expect(t.action == .setLimit(60))
        #expect(t.recurrence == .weekdays)
        #expect(t.active && t.wake && t.weekdays.isEmpty && !t.id.isEmpty)

        let encoded = #"{"id":"t1","action":{"type":"discharge","value":50},"start":"2026-12-03T07:00:00Z","recurrence":"weekly","weekdays":[2,4],"wake":false}"#
        guard case .success(.daemon(.scheduleAdd(let t2), _)) = APIRouter.route(req("POST", "/v1/schedule", body: encoded)) else {
            Issue.record("not routed"); return
        }
        #expect(t2.id == "t1" && t2.action == .dischargeTo(50) && t2.weekdays == [2, 4] && !t2.wake)
    }

    @Test(arguments: [
        ("POST", "/v1/schedule", #"{"action":"set-limit","start":"2026-12-03T07:00:00Z","recurrence":"once"}"#),
        ("POST", "/v1/schedule", #"{"action":"explode","start":"2026-12-03T07:00:00Z","recurrence":"once"}"#),
        ("POST", "/v1/schedule", #"{"action":"pause","start":"2026-12-03T07:00:00Z","recurrence":"once","weekdays":[9]}"#),
        ("POST", "/v1/schedule", ""),
        ("PUT", "/v1/config/limit", ""),
        ("PUT", "/v1/config/limit", "not json"),
        ("PUT", "/v1/config/limit", "{\"val\":1}"),
        ("POST", "/v1/actions/limit", "{}"),
        ("POST", "/v1/actions/limit", "{\"percent\":\"eighty\"}"),
        ("POST", "/v1/actions/discharge", "[1]"),
        ("POST", "/v1/actions/sleep-prevent", "{\"seconds\":0}"),
        ("POST", "/v1/actions/led", "{}"),
        ("POST", "/v1/actions/led", "{\"color\":\"purple\"}"),
        ("GET", "/v1/history?metric=bogus", ""),
        ("GET", "/v1/history?since=yesterday", ""),
        ("GET", "/v1/apps?threshold=extreme", ""),
        ("GET", "/v1/log?limit=-1", ""),
    ])
    func badParametersAre400(_ method: String, _ target: String, _ body: String) {
        guard case .failure(let e) = APIRouter.route(req(method, target, body: body)) else { Issue.record("accepted \(method) \(target)"); return }
        #expect(e.status == 400 && e.code == .usage, "\(method) \(target) \(body)")
    }

    @Test func unknownPathsAre404() {
        for target in ["/", "/v2/status", "/v1", "/v1/nope", "/v1/actions/explode", "/v1/config/a/b", "/v1/schedule/x/y"] {
            guard case .failure(let e) = APIRouter.route(req("GET", target)) else { Issue.record("\(target) accepted"); continue }
            #expect(e.status == 404, "\(target)")
        }
    }

    @Test func wrongMethodIs405WithAllow() {
        guard case .failure(let e) = APIRouter.route(req("POST", "/v1/status")) else { Issue.record("accepted"); return }
        #expect(e.status == 405 && e.allow == ["GET"])
        guard case .failure(let e2) = APIRouter.route(req("GET", "/v1/actions/pause")) else { Issue.record("accepted"); return }
        #expect(e2.status == 405 && e2.allow == ["POST"])
        guard case .failure(let e3) = APIRouter.route(req("PATCH", "/v1/config/limit")) else { Issue.record("accepted"); return }
        #expect(e3.allow == ["GET", "PUT", "DELETE"])
    }

    @Test func tokenSecretsAreNeverPresented() {
        let r = APIRouter.present(.apiTokenCreated(name: "x", token: "vct_secret"), as: .standard, pretty: false)
        #expect(r.status == 500)
        #expect(!String(decoding: r.body, as: UTF8.self).contains("vct_secret"))
        #expect(HTTPAPIServer.isTokenManagement(.apiTokenCreate(name: "x", readOnly: true)))
        #expect(!HTTPAPIServer.isTokenManagement(.status))
    }

    @Test func exitCodeToHTTPStatus() {
        let expected: [VChargeExitCode: Int] = [.usage: 400, .permissionDenied: 403, .unsupported: 501, .preconditionFailed: 409,
                                               .locked: 423, .daemonUnreachable: 503, .failure: 500, .success: 200]
        for code in VChargeExitCode.allCases { #expect(APIRouter.httpStatus(for: code) == expected[code]) }
    }

    @Test func durations() {
        #expect(APIRouter.parseDuration("90") == 90)
        #expect(APIRouter.parseDuration("30m") == 1800)
        #expect(APIRouter.parseDuration("24h") == 86_400)
        #expect(APIRouter.parseDuration("2w") == 1_209_600)
        #expect(APIRouter.parseDuration("h") == nil)
    }

    @Test func rateLimiterTokenBucket() {
        let clock = Locked<TimeInterval>(0)
        let rl = RateLimiter(requestsPerSecond: 2, burst: 3, now: { clock.withLock { $0 } })
        #expect((0..<3).allSatisfy { _ in rl.consume("a").allowed })
        let denied = rl.consume("a")
        #expect(!denied.allowed && denied.retryAfter > 0 && denied.retryAfter <= 0.5)
        #expect(rl.consume("b").allowed, "buckets are per key")
        clock.withLock { $0 = 0.5 }
        #expect(rl.consume("a").allowed)
        #expect(!rl.consume("a").allowed)
        clock.withLock { $0 = 100 }
        #expect((0..<3).allSatisfy { _ in rl.consume("a").allowed }, "refill caps at burst")
        #expect(!rl.consume("a").allowed)
    }
}
