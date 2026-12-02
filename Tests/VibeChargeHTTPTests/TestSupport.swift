import Foundation
import Network
import Testing
@testable import VibeChargeCore
@testable import VibeChargeHTTP

// MARK: - Fixtures

func sampleStatus(state: ChargeState = .sailing, percent: Int = 78, uptime: Int = 100) -> StatusSnapshot {
    StatusSnapshot(
        state: state, enforced: true, limit: 80, hardwareLimit: nil, targetLimit: 80,
        sailing: .init(enabled: true, interval: 5, lower: 75),
        battery: .init(percent: percent, hardwarePercent: 76, charging: false, temperatureC: 31.4, voltageV: 12.61, currentA: 0, timeRemainingMin: nil),
        adapter: .init(connected: true, name: "96W USB-C", watts: 96, drawW: 18.2, enabled: true),
        health: .init(maxCapacityPct: 91, cycles: 412),
        macosCalibration: .init(active: false), calibrationPhase: nil,
        heatProtection: .init(enabled: true, maxTempC: 35, tripped: false),
        sleep: .init(prevented: false, preventedUntil: nil, indefinitely: false),
        led: .system, warnings: [],
        daemon: .init(version: "0.1.0", uptimeSec: uptime, backend: "simulated", writesEnabled: true, capabilities: ["limit"]),
        power: PowerFlow(adapterInW: 20, batteryW: 0, systemLoadW: 18.2),
        designCapacitymAh: 8_693, fullChargeCapacitymAh: 7_910)
}

/// Records every call and answers with a configurable responder.
final class FakeDaemon: Sendable {
    let calls = Locked<[(DaemonRequest, CallerInfo)]>([])
    let responder: Locked<@Sendable (DaemonRequest) -> DaemonResponse>

    init(_ responder: @escaping @Sendable (DaemonRequest) -> DaemonResponse = FakeDaemon.defaultResponse) {
        self.responder = Locked(responder)
    }

    var handler: HTTPAPIServer.Handler {
        { [self] request, caller in
            calls.withLock { $0.append((request, caller)) }
            return responder.withLock { $0 }(request)
        }
    }

    var lastCall: (DaemonRequest, CallerInfo)? { calls.withLock { $0.last } }
    var callCount: Int { calls.withLock { $0.count } }

    func respond(_ r: @escaping @Sendable (DaemonRequest) -> DaemonResponse) { responder.withLock { $0 = r } }

    @Sendable static func defaultResponse(_ request: DaemonRequest) -> DaemonResponse {
        switch request {
        case .status: return .status(sampleStatus())
        case .configList: return .config(SettingsCatalogue.all.prefix(3).map { ConfigEntry($0, settings: Settings()) })
        case .configGet(let key), .configSet(let key, _):
            guard let d = SettingsCatalogue.descriptor(key) else { return .failure(DaemonFailure(.usage, "unknown setting '\(key)'")) }
            return .value(ConfigEntry(d, settings: Settings()))
        case .setLimit: return .value(ConfigEntry(SettingsCatalogue.descriptor("limit")!, settings: Settings()))
        case .scheduleList: return .schedule([])
        case .history(let m, _, _): return .history(HistorySeries(metric: m, points: [HistoryPoint(date: Date(timeIntervalSince1970: 1_800_000_000), value: 50)]))
        case .apps: return .apps([EnergyApp(pid: 42, name: "ExampleApp", bundleID: "com.example.app", energyImpact: 12.5, isBackground: false)])
        case .events: return .events([])
        default: return .ok(message: "done")
        }
    }
}

struct TestServer {
    let server: HTTPAPIServer
    let daemon: FakeDaemon
    let tokens: TokenStore
    let admin: String
    let reader: String
    let dir: URL
    var port: UInt16 { server.boundPort ?? 0 }
    var base: URL { URL(string: "http://127.0.0.1:\(port)")! }

    func stop() {
        server.stop()
        try? FileManager.default.removeItem(at: dir)
    }
}

func makeTempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vc-http-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func startServer(_ configure: (inout HTTPAPIConfiguration) -> Void = { _ in },
                 daemon: FakeDaemon = FakeDaemon(),
                 statusStream: (@Sendable () -> AsyncStream<StatusSnapshot>)? = nil) async throws -> TestServer {
    var config = HTTPAPIConfiguration(bind: .loopback, port: 0, rateLimit: .init(requestsPerSecond: 10_000, burst: 10_000))
    configure(&config)
    let dir = makeTempDir()
    let tokens = try TokenStore(fileURL: dir.appendingPathComponent("tokens.json"))
    let admin = try await tokens.create(name: "admin-test", readOnly: false)
    let reader = try await tokens.create(name: "homeassistant", readOnly: true)
    let server = HTTPAPIServer(configuration: config, tokens: tokens, handler: daemon.handler, statusStream: statusStream)
    try await server.start()
    return TestServer(server: server, daemon: daemon, tokens: tokens, admin: admin, reader: reader, dir: dir)
}

// MARK: - URLSession client

struct HTTPResult {
    var status: Int
    var headers: [String: String]
    var body: Data
    var text: String { String(decoding: body, as: UTF8.self) }
    func json() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }
    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

let testSession: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 10
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: c)
}()

func call(_ s: TestServer, _ method: String, _ path: String, token: String?, body: String? = nil,
          session: URLSession = testSession, scheme: String = "http") async throws -> HTTPResult {
    var req = URLRequest(url: URL(string: "\(scheme)://127.0.0.1:\(s.port)\(path)")!)
    req.httpMethod = method
    if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body { req.httpBody = Data(body.utf8); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    let (data, response) = try await session.data(for: req)
    let http = try #require(response as? HTTPURLResponse)
    var headers: [String: String] = [:]
    for (k, v) in http.allHeaderFields { headers["\(k)"] = "\(v)" }
    return HTTPResult(status: http.statusCode, headers: headers, body: data)
}

// MARK: - Raw TCP client (for malformed requests, keep-alive and SSE)

final class RawClient: Sendable {
    let channel: Channel

    init(port: UInt16) async throws {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        channel = Channel(connection: conn)
        let once = Locked(false)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { st in
                let r: Result<Void, Error>?
                switch st {
                case .ready: r = .success(())
                case .failed(let e), .waiting(let e): r = .failure(e)
                case .cancelled: r = .failure(CancellationError())
                default: r = nil
                }
                guard let r else { return }
                if once.withLock({ v -> Bool in defer { v = true }; return !v }) { cont.resume(with: r) }
            }
            conn.start(queue: .global())
        }
    }

    func send(_ text: String) async throws { try await channel.send(Data(text.utf8)) }
    func send(_ data: Data) async throws { try await channel.send(data) }

    /// Reads until `done` returns true, EOF, or the timeout (then the connection is cancelled).
    /// Returns the text read and whether the peer closed.
    func read(timeout: Duration = .seconds(5), until done: @escaping (String) -> Bool = { _ in false }) async -> (text: String, closed: Bool) {
        let conn = channel.connection
        let timer = Task { try? await Task.sleep(for: timeout); if !Task.isCancelled { conn.cancel() } }
        defer { timer.cancel() }
        var data = Data()
        while true {
            do {
                guard let chunk = try await channel.receive() else { return (String(decoding: data, as: UTF8.self), true) }
                data.append(chunk)
                if done(String(decoding: data, as: UTF8.self)) { return (String(decoding: data, as: UTF8.self), false) }
            } catch {
                return (String(decoding: data, as: UTF8.self), true)
            }
        }
    }

    /// Reads one complete response with a Content-Length body.
    func readResponse(timeout: Duration = .seconds(5)) async -> String {
        await read(timeout: timeout) { text in
            guard let headEnd = text.range(of: "\r\n\r\n") else { return false }
            let head = text[..<headEnd.lowerBound].lowercased()
            guard let line = head.split(separator: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
                  let n = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) else { return true }
            return text.utf8.count - text[..<headEnd.upperBound].utf8.count >= n
        }.text
    }

    func close() { channel.connection.cancel() }
}

func statusLine(_ response: String) -> Int? {
    guard let line = response.split(separator: "\r\n").first else { return nil }
    let parts = line.split(separator: " ")
    return parts.count >= 2 ? Int(parts[1]) : nil
}
