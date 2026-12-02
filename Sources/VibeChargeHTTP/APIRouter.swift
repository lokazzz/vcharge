import Foundation
import VibeChargeCore

// Maps HTTP requests to daemon requests and daemon responses to HTTP responses (PID §6.8).
// Pure functions, no sockets: unit-testable on their own.

/// An error returned to the HTTP client as `{"error":{"code":N,"name":"…","message":"…"}}`.
/// `code`/`name` are the CLI exit code and its name (PID §6.6), so scripts can share error handling.
public struct APIError: Error, Sendable, Equatable {
    public var status: Int
    public var code: VChargeExitCode
    public var message: String
    /// For 405: the methods the resource supports.
    public var allow: [String]?
    /// For 429: seconds until a retry can succeed.
    public var retryAfter: Int?

    public init(status: Int, code: VChargeExitCode, message: String, allow: [String]? = nil, retryAfter: Int? = nil) {
        self.status = status; self.code = code; self.message = message; self.allow = allow; self.retryAfter = retryAfter
    }

    static func usage(_ message: String) -> APIError { APIError(status: 400, code: .usage, message: message) }
    static func notFound(_ path: String) -> APIError { APIError(status: 404, code: .usage, message: "no such endpoint: \(path)") }
    static func methodNotAllowed(_ method: String, _ path: String, allow: [String]) -> APIError {
        APIError(status: 405, code: .usage, message: "\(method) is not supported on \(path)", allow: allow)
    }
}

/// How a daemon response is rendered for a route.
enum Presentation: Sendable, Equatable {
    case standard
    /// `GET /v1/state`: `{"schema":1,"state":"…"}` (same as `vcharge state --json`).
    case state
    /// `GET /v1/health`: subset of the status snapshot.
    case health
    /// Successful responses use 201 Created.
    case created
}

enum Route: Sendable, Equatable {
    case daemon(DaemonRequest, Presentation)
    /// `GET /v1/events`: Server-Sent Events.
    case events
}

public enum APIRouter {
    /// Endpoint actions accepted by `POST /v1/actions/{name}`.
    public static let actionNames = ["pause", "resume", "discharge", "discharge-stop", "topup", "topup-stop",
                                     "calibrate", "calibrate-stop", "sleep-prevent", "sleep-allow", "limit", "led"]

    static let defaultHistorySeconds = 24 * 3600
    static let defaultHistoryPoints = 500
    static let defaultLogLimit = 100

    // MARK: Routing

    static func route(_ r: HTTPRequest) -> Result<Route, APIError> {
        let path = r.path
        guard r.pathSegments.first == "v1" else { return .failure(.notFound(path)) }
        let s = Array(r.pathSegments.dropFirst())
        let m = r.method

        func only(_ allowed: [String], _ build: () throws -> Route) -> Result<Route, APIError> {
            guard allowed.contains(m) else { return .failure(.methodNotAllowed(m, path, allow: allowed)) }
            do { return .success(try build()) } catch let e as APIError { return .failure(e) } catch { return .failure(.usage("\(error)")) }
        }

        switch s.count {
        case 1:
            switch s[0] {
            case "status": return only(["GET"]) { .daemon(.status, .standard) }
            case "state": return only(["GET"]) { .daemon(.status, .state) }
            case "health": return only(["GET"]) { .daemon(.status, .health) }
            case "config": return only(["GET"]) { .daemon(.configList, .standard) }
            case "history": return only(["GET"]) { try history(r.query) }
            case "apps": return only(["GET"]) { try apps(r.query) }
            case "log": return only(["GET"]) { .daemon(.events(limit: try intParam(r.query, "limit", default: defaultLogLimit, 1...10_000)), .standard) }
            case "power-mode": return only(["GET"]) { .daemon(.powerMode, .standard) }
            case "events": return only(["GET"]) { .events }
            case "schedule":
                if m == "POST" { return only(["GET", "POST"]) { .daemon(.scheduleAdd(try scheduleTask(r.body)), .created) } }
                return only(["GET", "POST"]) { .daemon(.scheduleList, .standard) }
            default: return .failure(.notFound(path))
            }
        case 2:
            switch s[0] {
            case "config":
                let key = s[1]
                switch m {
                case "PUT": return only(["GET", "PUT", "DELETE"]) { .daemon(.configSet(key: key, value: try configValue(r.body)), .standard) }
                case "DELETE": return only(["GET", "PUT", "DELETE"]) { .daemon(.configReset(key: key), .standard) }
                default: return only(["GET", "PUT", "DELETE"]) { .daemon(.configGet(key: key), .standard) }
                }
            case "actions":
                guard actionNames.contains(s[1]) else { return .failure(.notFound(path)) }
                return only(["POST"]) { .daemon(try action(s[1], body: r.body), .standard) }
            case "schedule":
                if s[1] == "history" {
                    return only(["GET"]) { .daemon(.scheduleHistory(limit: try intParam(r.query, "limit", default: defaultLogLimit, 1...10_000)), .standard) }
                }
                return only(["DELETE"]) { .daemon(.scheduleRemove(id: s[1]), .standard) }
            default: return .failure(.notFound(path))
            }
        case 3 where s[0] == "schedule":
            let id = s[1]
            switch s[2] {
            case "enable": return only(["POST"]) { .daemon(.scheduleSetActive(id: id, active: true), .standard) }
            case "disable": return only(["POST"]) { .daemon(.scheduleSetActive(id: id, active: false), .standard) }
            case "run": return only(["POST"]) { .daemon(.scheduleRun(id: id), .standard) }
            default: return .failure(.notFound(path))
            }
        default:
            return .failure(.notFound(path))
        }
    }

    // MARK: Parameters

    private struct ValueBody: Decodable { let value: SettingValue }
    private struct ToBody: Decodable { let to: Int? }
    private struct SecondsBody: Decodable { let seconds: Int? }
    private struct PercentBody: Decodable { let percent: Int? }
    private struct ColorBody: Decodable { let color: String? }
    private struct EmptyBody: Decodable {}

    static func decodeBody<T: Decodable>(_ type: T.Type, _ body: Data) throws -> T {
        let data = body.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }) ? Data("{}".utf8) : body
        do { return try VChargeJSON.decoder().decode(T.self, from: data) } catch {
            throw APIError.usage("invalid JSON body: \(describe(error))")
        }
    }

    static func configValue(_ body: Data) throws -> String {
        guard !body.isEmpty else { throw APIError.usage("PUT /v1/config/{key} needs a body like {\"value\": 80}") }
        return try decodeBody(ValueBody.self, body).value.text
    }

    static func action(_ name: String, body: Data) throws -> DaemonRequest {
        switch name {
        case "pause": _ = try decodeBody(EmptyBody.self, body); return .pause
        case "resume": _ = try decodeBody(EmptyBody.self, body); return .resume
        case "discharge": return .discharge(to: try decodeBody(ToBody.self, body).to)
        case "discharge-stop": _ = try decodeBody(EmptyBody.self, body); return .stopDischarge
        case "topup": _ = try decodeBody(EmptyBody.self, body); return .topUp(start: true)
        case "topup-stop": _ = try decodeBody(EmptyBody.self, body); return .topUp(start: false)
        case "calibrate": _ = try decodeBody(EmptyBody.self, body); return .calibrate(start: true)
        case "calibrate-stop": _ = try decodeBody(EmptyBody.self, body); return .calibrate(start: false)
        case "sleep-prevent":
            let seconds = try decodeBody(SecondsBody.self, body).seconds
            if let seconds, seconds <= 0 { throw APIError.usage("'seconds' must be positive (omit it to prevent sleep indefinitely)") }
            return .preventSleep(seconds: seconds)
        case "sleep-allow": _ = try decodeBody(EmptyBody.self, body); return .allowSleep
        case "limit":
            guard let percent = try decodeBody(PercentBody.self, body).percent else {
                throw APIError.usage("POST /v1/actions/limit needs a body like {\"percent\": 80}")
            }
            return .setLimit(percent)
        case "led":
            // "auto" (or "system") hands the LED back to the policy; anything else is a manual override (F10).
            guard let color = try decodeBody(ColorBody.self, body).color else {
                throw APIError.usage("POST /v1/actions/led needs a body like {\"color\": \"green\"}")
            }
            switch color {
            case "auto", "system": return .setLED(nil)
            case "green", "orange", "orange-blink", "off": return .setLED(LEDColor(rawValue: color))
            default: throw APIError.usage("'color' must be auto|green|orange|orange-blink|off")
            }
        default:
            throw APIError.usage("unknown action '\(name)'")
        }
    }

    static func intParam(_ q: [String: String], _ name: String, default def: Int, _ range: ClosedRange<Int>) throws -> Int {
        guard let text = q[name] else { return def }
        guard let n = Int(text), range.contains(n) else { throw APIError.usage("'\(name)' must be an integer in \(range.lowerBound)...\(range.upperBound)") }
        return n
    }

    static func history(_ q: [String: String]) throws -> Route {
        let metricText = q["metric"] ?? HistoryMetric.level.rawValue
        let aliases: [String: HistoryMetric] = ["temp": .temperature, "system-load": .systemLoad, "adapter-power": .adapterPower]
        guard let metric = HistoryMetric(rawValue: metricText) ?? aliases[metricText] else {
            throw APIError.usage("unknown metric '\(metricText)' (expected \(HistoryMetric.allCases.map(\.rawValue).joined(separator: "|")))")
        }
        let since = try q["since"].map { (t: String) throws -> Int in
            guard let s = parseDuration(t), s > 0 else { throw APIError.usage("'since' must be a duration like 90m, 24h, 7d or a number of seconds") }
            return s
        } ?? defaultHistorySeconds
        let points = try intParam(q, "points", default: defaultHistoryPoints, 1...10_000)
        return .daemon(.history(metric: metric, sinceSeconds: since, maxPoints: points), .standard)
    }

    static func apps(_ q: [String: String]) throws -> Route {
        var threshold: AppsThreshold?
        if let t = q["threshold"] {
            guard let v = AppsThreshold(rawValue: t) else { throw APIError.usage("'threshold' must be low|medium|high") }
            threshold = v
        }
        var background: Bool?
        if let b = q["include-background"] ?? q["includeBackground"] {
            switch b.lowercased() {
            case "1", "true", "on", "yes", "": background = true
            case "0", "false", "off", "no": background = false
            default: throw APIError.usage("'include-background' must be true or false")
            }
        }
        return .daemon(.apps(threshold: threshold, includeBackground: background), .standard)
    }

    /// `90`, `90s`, `30m`, `24h`, `7d`, `2w` → seconds.
    static func parseDuration(_ text: String) -> Int? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard let last = t.last else { return nil }
        let units: [Character: Int] = ["s": 1, "m": 60, "h": 3600, "d": 86_400, "w": 604_800]
        if let mult = units[last] {
            guard let n = Int(t.dropLast()), n >= 0 else { return nil }
            return n.multipliedReportingOverflow(by: mult).overflow ? nil : n * mult
        }
        return Int(t)
    }

    // MARK: Schedule body

    /// `POST /v1/schedule` body. `action` is either the CLI spelling (`"set-limit"` + `"value": 80`) or the
    /// encoded `ScheduleAction` object as returned by `GET /v1/schedule` (e.g. `{"type":"set-limit","value":80}`).
    struct ScheduleTaskBody: Decodable {
        var id: String?
        var name: String?
        var action: ScheduleAction
        var start: Date
        var recurrence: Recurrence
        var weekdays: [Int]?
        var active: Bool?
        var wake: Bool?
        var timeZoneID: String?

        enum CodingKeys: String, CodingKey { case id, name, action, value, start, recurrence, weekdays, active, wake, timeZoneID }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id)
            name = try c.decodeIfPresent(String.self, forKey: .name)
            if let spelled = try? c.decode(String.self, forKey: .action) {
                let value = try c.decodeIfPresent(Int.self, forKey: .value)
                func needValue() throws -> Int {
                    guard let value else {
                        throw DecodingError.dataCorruptedError(forKey: .value, in: c, debugDescription: "action '\(spelled)' needs 'value'")
                    }
                    return value
                }
                switch spelled {
                case "set-limit": action = .setLimit(try needValue())
                case "discharge": action = .dischargeTo(try needValue())
                case "calibrate": action = .calibrate
                case "topup": action = .topUp
                case "pause": action = .pause
                case "lpm-on": action = .lowPowerOn
                case "lpm-off": action = .lowPowerOff
                default:
                    throw DecodingError.dataCorruptedError(forKey: .action, in: c, debugDescription:
                        "unknown action '\(spelled)' (expected set-limit|calibrate|topup|pause|discharge|lpm-on|lpm-off)")
                }
            } else {
                action = try c.decode(ScheduleAction.self, forKey: .action)
            }
            start = try c.decode(Date.self, forKey: .start)
            recurrence = try c.decode(Recurrence.self, forKey: .recurrence)
            weekdays = try c.decodeIfPresent([Int].self, forKey: .weekdays)
            active = try c.decodeIfPresent(Bool.self, forKey: .active)
            wake = try c.decodeIfPresent(Bool.self, forKey: .wake)
            timeZoneID = try c.decodeIfPresent(String.self, forKey: .timeZoneID)
        }
    }

    static func scheduleTask(_ body: Data) throws -> ScheduleTask {
        guard !body.isEmpty else { throw APIError.usage("POST /v1/schedule needs a JSON task body") }
        let b = try decodeBody(ScheduleTaskBody.self, body)
        if let days = b.weekdays, !days.allSatisfy({ (1...7).contains($0) }) {
            throw APIError.usage("'weekdays' must contain values 1 (Sunday) … 7 (Saturday)")
        }
        return ScheduleTask(id: b.id ?? UUID().uuidString, name: b.name, action: b.action, start: b.start,
                            recurrence: b.recurrence, weekdays: b.weekdays ?? [], active: b.active ?? true,
                            wake: b.wake ?? true, timeZoneID: b.timeZoneID)
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.typeMismatch(_, let ctx), DecodingError.valueNotFound(_, let ctx), DecodingError.dataCorrupted(let ctx):
            let path = ctx.codingPath.map(\.stringValue).filter { !$0.isEmpty }.joined(separator: ".")
            return path.isEmpty ? ctx.debugDescription : "\(path): \(ctx.debugDescription)"
        case DecodingError.keyNotFound(let key, _):
            return "missing '\(key.stringValue)'"
        default:
            return "\(error)"
        }
    }

    // MARK: Responses

    /// HTTP status for a daemon failure code (PID §6.6 → HTTP).
    public static func httpStatus(for code: VChargeExitCode) -> Int {
        switch code {
        case .success: 200
        case .usage: 400
        case .permissionDenied: 403
        case .unsupported: 501
        case .preconditionFailed: 409
        case .locked: 423
        case .daemonUnreachable: 503
        case .failure: 500
        }
    }

    struct ErrorBody: Encodable {
        struct Inner: Encodable { let code: Int32; let name: String; let message: String }
        let error: Inner
    }

    struct OKBody: Encodable { let ok = true; let message: String? }
    struct StateBody: Encodable { let schema: Int; let state: ChargeState }
    struct HealthBody: Encodable {
        let schema: Int
        let state: ChargeState
        let enforced: Bool
        let health: StatusSnapshot.Health
        let designCapacitymAh: Int?
        let fullChargeCapacitymAh: Int?
        let temperatureC: Double?
        let warnings: [String]
        let daemon: StatusSnapshot.Daemon
    }

    static func json<T: Encodable>(_ status: Int, _ value: T, pretty: Bool = false) -> HTTPResponse {
        let body = (try? VChargeJSON.encoder(pretty: pretty).encode(value)) ?? Data("{}".utf8)
        var data = body; data.append(10)  // trailing newline, like the CLI
        return HTTPResponse(status: status, headers: commonHeaders(contentType: "application/json; charset=utf-8"), body: data)
    }

    static func commonHeaders(contentType: String) -> HTTPHeaders {
        HTTPHeaders([("Content-Type", contentType), ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff")])
    }

    public static func errorResponse(_ e: APIError) -> HTTPResponse {
        var r = json(e.status, ErrorBody(error: .init(code: e.code.rawValue, name: "\(e.code)", message: e.message)))
        if let allow = e.allow { r.headers.add("Allow", allow.joined(separator: ", ")) }
        if let s = e.retryAfter { r.headers.add("Retry-After", String(s)) }
        if e.status == 401 { r.headers.add("WWW-Authenticate", "Bearer realm=\"vcharge\"") }
        return r
    }

    static func present(_ response: DaemonResponse, as presentation: Presentation, pretty: Bool) -> HTTPResponse {
        let ok = presentation == .created ? 201 : 200
        switch response {
        case .failure(let f):
            return errorResponse(APIError(status: httpStatus(for: f.code), code: f.code, message: f.message))
        case .status(let s):
            switch presentation {
            case .state: return json(ok, StateBody(schema: s.schema, state: s.state), pretty: pretty)
            case .health:
                return json(ok, HealthBody(schema: s.schema, state: s.state, enforced: s.enforced, health: s.health,
                                           designCapacitymAh: s.designCapacitymAh, fullChargeCapacitymAh: s.fullChargeCapacitymAh,
                                           temperatureC: s.battery.temperatureC, warnings: s.warnings, daemon: s.daemon), pretty: pretty)
            default: return json(ok, s, pretty: pretty)
            }
        case .config(let entries): return json(ok, entries, pretty: pretty)
        case .value(let entry): return json(ok, entry, pretty: pretty)
        case .ok(let message): return json(ok, OKBody(message: message), pretty: pretty)
        case .events(let records): return json(ok, records, pretty: pretty)
        case .schedule(let entries): return json(ok, entries, pretty: pretty)
        case .scheduleHistory(let runs): return json(ok, runs, pretty: pretty)
        case .history(let series): return json(ok, series, pretty: pretty)
        case .apps(let apps): return json(ok, apps, pretty: pretty)
        case .powerMode(let state): return json(ok, state, pretty: pretty)
        case .diagnostics(let d): return json(ok, d, pretty: pretty)
        // Token management is CLI-only (no route produces these requests); never put a secret on the wire.
        case .apiTokens(let tokens): return json(ok, tokens, pretty: pretty)
        case .apiTokenCreated:
            return errorResponse(APIError(status: 500, code: .failure, message: "token secrets are not served over HTTP"))
        case .apiCertificate(let fp):
            struct Body: Encodable { let sha256Fingerprint: String? }
            return json(ok, Body(sha256Fingerprint: fp), pretty: pretty)
        }
    }
}
