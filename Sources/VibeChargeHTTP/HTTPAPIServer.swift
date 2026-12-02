import Foundation
import Network
import VibeChargeCore

/// The opt-in local HTTP API (PID §6.8), served with Network.framework.
///
/// Every request needs `Authorization: Bearer vct_…`. Authenticated callers reach the daemon as
/// `CallerInfo(uid: UInt32.max, userName: "token:<name>", isAdmin: !readOnly, sshClient: "http:<client ip>")`.
/// The daemon's audit log records `sshClient` as the client-address field, so HTTP writes are logged with
/// the client IP; the token name travels in `userName`.
public final class HTTPAPIServer: Sendable {
    public typealias Handler = @Sendable (DaemonRequest, CallerInfo) async -> DaemonResponse

    public let configuration: HTTPAPIConfiguration
    private let tokens: TokenStore
    private let handler: Handler
    private let statusStream: (@Sendable () -> AsyncStream<StatusSnapshot>)?
    private let limiter: RateLimiter
    /// Separate bucket per client address for failed authentication attempts.
    private let authFailureLimiter: RateLimiter
    private let queue = DispatchQueue(label: "vibecharge.http-api")
    private let state = Locked(ServerState())

    private struct ServerState {
        var listener: NWListener?
        var running = false
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    }

    public init(configuration: HTTPAPIConfiguration, tokens: TokenStore,
                handler: @escaping @Sendable (DaemonRequest, CallerInfo) async -> DaemonResponse,
                statusStream: (@Sendable () -> AsyncStream<StatusSnapshot>)? = nil) {
        self.configuration = configuration
        self.tokens = tokens
        self.handler = handler
        self.statusStream = statusStream
        self.limiter = RateLimiter(requestsPerSecond: configuration.rateLimit.requestsPerSecond, burst: configuration.rateLimit.burst)
        self.authFailureLimiter = RateLimiter(requestsPerSecond: configuration.rateLimit.requestsPerSecond,
                                              burst: configuration.rateLimit.burst)
    }

    deinit { stop() }

    /// The listening port once started (useful with port 0).
    public var boundPort: UInt16? { state.withLock { $0.listener?.port?.rawValue } }

    /// Number of open client connections.
    public var connectionCount: Int { state.withLock { $0.connections.count } }

    /// Binds and starts listening. Throws `HTTPAPIError.tlsRequiredForNonLoopback` for a
    /// non-loopback bind without a TLS identity (PID §6.8), before any socket is opened.
    public func start() async throws {
        if configuration.bind != .loopback && configuration.tls == nil { throw HTTPAPIError.tlsRequiredForNonLoopback }
        guard state.withLock({ $0.listener == nil }) else { throw HTTPAPIError.alreadyStarted }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params: NWParameters
        if let source = configuration.tls {
            let identity = try TLSIdentityLoader.load(source)
            params = NWParameters(tls: try TLSIdentityLoader.tlsOptions(identity: identity), tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }
        params.allowLocalEndpointReuse = true

        let port = configuration.port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: configuration.port) ?? .any)
        let listener: NWListener
        do {
            switch configuration.bind {
            case .loopback:
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
                listener = try NWListener(using: params)
            case .any:
                listener = try NWListener(using: params, on: port)
            }
        } catch {
            throw HTTPAPIError.listenerFailed("\(error)")
        }

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }
        state.withLock { $0.listener = listener; $0.running = true }

        let resumed = Locked(false)
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                listener.stateUpdateHandler = { st in
                    let result: Result<Void, Error>?
                    switch st {
                    case .ready: result = .success(())
                    case .failed(let e), .waiting(let e): result = .failure(HTTPAPIError.listenerFailed("\(e)"))
                    case .cancelled: result = .failure(HTTPAPIError.listenerFailed("cancelled"))
                    default: result = nil
                    }
                    guard let result else { return }
                    let first = resumed.withLock { r -> Bool in defer { r = true }; return !r }
                    if first { cont.resume(with: result) }
                }
                listener.start(queue: queue)
            }
        } catch {
            stop()
            throw error
        }
    }

    /// Stops listening and closes every connection (including event streams).
    public func stop() {
        let (listener, connections, tasks) = state.withLock { s in
            defer { s.listener = nil; s.running = false; s.connections = [:]; s.tasks = [:] }
            return (s.listener, Array(s.connections.values), Array(s.tasks.values))
        }
        listener?.cancel()
        tasks.forEach { $0.cancel() }
        connections.forEach { $0.cancel() }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let accepted = state.withLock { s -> Bool in
            guard s.running, s.connections.count < configuration.maxConnections else { return false }
            s.connections[id] = connection
            return true
        }
        guard accepted else { connection.cancel(); return }

        connection.stateUpdateHandler = { st in
            switch st {
            case .failed, .waiting: connection.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        let channel = Channel(connection: connection)
        let task = Task { [weak self] in
            guard let self else { connection.cancel(); return }
            await self.serve(channel)
            connection.cancel()
            self.state.withLock { s in s.connections[id] = nil; s.tasks[id] = nil }
        }
        state.withLock { s in
            // The task may already have finished (and removed itself) by now.
            if s.connections[id] != nil { s.tasks[id] = task }
        }
    }

    private enum ReadOutcome {
        case request(HTTPRequest)
        case rejected(HTTPParseError)
        case closed
    }

    private func serve(_ channel: Channel) async {
        var buffer: [UInt8] = []
        let remote = channel.remoteAddress
        while !Task.isCancelled {
            switch await readRequest(channel, buffer: &buffer) {
            case .closed:
                return
            case .rejected(let error):
                let response = APIRouter.errorResponse(APIError(status: error.status, code: .usage, message: error.message))
                try? await channel.send(response.serialized(keepAlive: false))
                await channel.closeGracefully()
                return
            case .request(let request):
                switch await dispatch(request, remote: remote) {
                case .response(let response):
                    let keepAlive = request.keepAlive && !Task.isCancelled
                    do { try await channel.send(response.serialized(keepAlive: keepAlive)) } catch { return }
                    if !keepAlive { await channel.closeGracefully(); return }
                case .events(let caller, let token):
                    await streamEvents(channel, caller: caller, token: token, pretty: false)
                    return
                }
            }
        }
    }

    /// Reads one complete request, enforcing the size limits and `requestTimeout`.
    private func readRequest(_ channel: Channel, buffer: inout [UInt8]) async -> ReadOutcome {
        let timeout = configuration.requestTimeout
        let timer = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { channel.connection.cancel() }
        }
        defer { timer.cancel() }

        var sentContinue = false
        while true {
            switch HTTPRequestParser.parse(buffer, maxHeadBytes: configuration.maxHeadBytes, maxBodyBytes: configuration.maxBodyBytes) {
            case .complete(let request, let consumed):
                buffer.removeFirst(consumed)
                return .request(request)
            case .failure(let error):
                return .rejected(error)
            case .needMore(let expectsContinue):
                if expectsContinue && !sentContinue {
                    sentContinue = true
                    try? await channel.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
            }
            do {
                guard let data = try await channel.receive() else {
                    // Peer closed. A partial request is answered with 400 if we can still write.
                    return buffer.isEmpty ? .closed : .rejected(.malformed("connection closed mid-request"))
                }
                buffer.append(contentsOf: data)
            } catch {
                return .closed
            }
        }
    }

    // MARK: - Dispatch (auth → read-only → rate limit → route → daemon)

    private enum Dispatch {
        case response(HTTPResponse)
        case events(CallerInfo, token: String)
    }

    private func dispatch(_ request: HTTPRequest, remote: String) async -> Dispatch {
        func fail(_ e: APIError) -> Dispatch { .response(APIRouter.errorResponse(e)) }

        guard let token = Self.bearerToken(request.headers), let info = await tokens.verify(token) else {
            let d = authFailureLimiter.consume("ip:\(remote)")
            if !d.allowed {
                return fail(APIError(status: 429, code: .failure, message: "too many failed authentication attempts",
                                     retryAfter: Int(d.retryAfter.rounded(.up))))
            }
            let missing = request.headers["Authorization"] == nil
            return fail(APIError(status: 401, code: .permissionDenied,
                                 message: missing ? "missing bearer token (Authorization: Bearer vct_…)" : "invalid or revoked token"))
        }
        // Rate limit first, so rejected requests (e.g. writes with a read-only token) also count.
        let decision = limiter.consume("token:\(info.name)")
        if !decision.allowed {
            return fail(APIError(status: 429, code: .failure, message: "rate limit exceeded for token '\(info.name)'",
                                 retryAfter: max(1, Int(decision.retryAfter.rounded(.up)))))
        }
        if info.readOnly && request.method != "GET" {
            return fail(APIError(status: 403, code: .permissionDenied, message: "token '\(info.name)' is read-only (GET only)"))
        }

        let caller = CallerInfo(uid: UInt32.max, userName: "token:\(info.name)", isAdmin: !info.readOnly, sshClient: "http:\(remote)")
        switch APIRouter.route(request) {
        case .failure(let e):
            return fail(e)
        case .success(.events):
            return .events(caller, token: token)
        case .success(.daemon(let daemonRequest, let presentation)):
            if Self.isTokenManagement(daemonRequest) {
                return fail(APIError(status: 403, code: .permissionDenied, message: "API token management is only available via vcharge"))
            }
            if info.readOnly && daemonRequest.isWrite {
                return fail(APIError(status: 403, code: .permissionDenied, message: "token '\(info.name)' is read-only"))
            }
            let response = await handler(daemonRequest, caller)
            let pretty = request.query["pretty"].map { $0 != "0" && $0 != "false" } ?? false
            return .response(APIRouter.present(response, as: presentation, pretty: pretty))
        }
    }

    /// Token and certificate management stays CLI-only (defence in depth: no route maps to these).
    static func isTokenManagement(_ r: DaemonRequest) -> Bool {
        switch r {
        case .apiTokenList, .apiTokenCreate, .apiTokenRevoke, .apiCertificate: true
        default: false
        }
    }

    static func bearerToken(_ headers: HTTPHeaders) -> String? {
        guard let value = headers["Authorization"] else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else { return nil }
        let token = parts[1].trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    // MARK: - Server-Sent Events

    private enum SSEItem: Sendable {
        case status(StatusSnapshot)
        case failure(DaemonFailure)
        case keepalive
        case revoked
    }

    private func streamEvents(_ channel: Channel, caller: CallerInfo, token: String, pretty: Bool) async {
        var head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n"
        head += "retry: 5000\n\n"
        do { try await channel.send(Data(head.utf8)) } catch { return }

        let (items, continuation) = AsyncStream<SSEItem>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let handler = self.handler
        let statusStream = self.statusStream
        let poll = configuration.eventsPollInterval
        let keepalive = configuration.eventsKeepaliveInterval
        let tokens = self.tokens

        await withTaskGroup(of: Void.self) { group in
            // Source of snapshots.
            group.addTask {
                if let statusStream {
                    // Send the current state first, then follow the stream.
                    if case .status(let s) = await handler(.status, caller) { continuation.yield(.status(s)) }
                    for await s in statusStream() { continuation.yield(.status(s)) }
                    continuation.finish()
                } else {
                    while !Task.isCancelled {
                        switch await handler(.status, caller) {
                        case .status(let s): continuation.yield(.status(s))
                        case .failure(let f): continuation.yield(.failure(f))
                        default: break
                        }
                        try? await Task.sleep(for: poll)
                    }
                }
            }
            // Keepalive comments.
            group.addTask {
                while !Task.isCancelled {
                    try? await Task.sleep(for: keepalive)
                    if Task.isCancelled { break }
                    continuation.yield(.keepalive)
                }
            }
            // Token revocation: re-check the bearer token while the stream is open and end it once revoked.
            group.addTask {
                while !Task.isCancelled {
                    try? await Task.sleep(for: min(poll, keepalive))
                    if Task.isCancelled { break }
                    if await !tokens.isValid(token) {
                        continuation.yield(.revoked)
                        continuation.finish()
                        break
                    }
                }
            }
            // Peer close detection (clients do not send anything after the request).
            group.addTask {
                while !Task.isCancelled {
                    do { if try await channel.receive() == nil { break } } catch { break }
                }
                continuation.finish()
            }

            var lastStatus: StatusSnapshot?
            var lastFailure: DaemonFailure?
            for await item in items {
                var chunk: String?
                switch item {
                case .status(let s):
                    let normalized = Self.normalizedForChange(s)
                    if normalized != lastStatus {
                        lastStatus = normalized; lastFailure = nil
                        if let json = try? VChargeJSON.encoder().encode(s) {
                            chunk = "event: status\ndata: \(String(decoding: json, as: UTF8.self))\n\n"
                        }
                    }
                case .failure(let f):
                    if f != lastFailure {
                        lastFailure = f; lastStatus = nil
                        let body = APIRouter.ErrorBody(error: .init(code: f.code.rawValue, name: "\(f.code)", message: f.message))
                        if let json = try? VChargeJSON.encoder().encode(body) {
                            chunk = "event: error\ndata: \(String(decoding: json, as: UTF8.self))\n\n"
                        }
                    }
                case .keepalive:
                    chunk = ": keepalive\n\n"
                case .revoked:
                    let body = APIRouter.ErrorBody(error: .init(code: VChargeExitCode.permissionDenied.rawValue,
                                                                name: "permissionDenied", message: "token revoked"))
                    if let json = try? VChargeJSON.encoder().encode(body) {
                        chunk = "event: error\ndata: \(String(decoding: json, as: UTF8.self))\n\n"
                    }
                }
                if let chunk {
                    do { try await channel.send(Data(chunk.utf8)) } catch { break }
                }
            }
            channel.connection.cancel()
            group.cancelAll()
        }
    }

    /// Fields that change on every poll (uptime) are ignored when deciding whether to emit an event.
    static func normalizedForChange(_ s: StatusSnapshot) -> StatusSnapshot {
        var n = s
        n.daemon.uptimeSec = 0
        return n
    }
}

// MARK: - Async wrapper around NWConnection

struct Channel: Sendable {
    let connection: NWConnection

    var remoteAddress: String {
        switch connection.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let a): return "\(a)"
            case .ipv6(let a): return "\(a)"
            case .name(let n, _): return n
            @unknown default: return "\(host)"
            }
        default:
            return "unknown"
        }
    }

    /// Next chunk of bytes, or nil at end of stream.
    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let data, !data.isEmpty { cont.resume(returning: data) }
                else if let error { cont.resume(throwing: error) }
                else if isComplete { cont.resume(returning: nil) }
                else { cont.resume(returning: Data()) }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Half-closes, then discards input until the peer closes (max ~1 s) so the client reliably
    /// receives the response instead of a TCP reset caused by unread request bytes.
    func closeGracefully() async {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        let conn = connection
        let timer = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { conn.cancel() }
        }
        var drained = 0
        while drained < 1 << 20 {
            guard let data = try? await receive() else { break }
            drained += data.count
        }
        timer.cancel()
        connection.cancel()
    }
}

/// Minimal lock-protected box.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}
