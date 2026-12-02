import Foundation
import VibeChargeCore

/// Client side of the daemon API. Implementations: in-process (tests, simulator) and XPC.
public protocol DaemonClient: Sendable {
    func send(_ request: DaemonRequest) async throws -> DaemonResponse
}

/// Calls a `DaemonService` directly, but still round-trips through JSON so the codec is exercised exactly
/// as in production.
public struct InProcessClient: DaemonClient {
    public let service: DaemonService
    public let caller: CallerInfo

    public init(service: DaemonService, caller: CallerInfo) { self.service = service; self.caller = caller }

    public func send(_ request: DaemonRequest) async throws -> DaemonResponse {
        let data = try VChargeJSON.encoder().encode(request)
        let reply = await service.handle(data: data, caller: caller)
        return try VChargeJSON.decoder().decode(DaemonResponse.self, from: reply)
    }
}

// MARK: - XPC

/// Wire protocol: one method carrying a JSON `DaemonRequest` plus CLI-supplied metadata.
@objc public protocol VChargeXPCProtocol {
    func handle(_ request: Data, metadata: [String: String], withReply reply: @escaping @Sendable (Data) -> Void)
}

/// Connects to the daemon's Mach service. `privileged` must be true for the system LaunchDaemon.
public final class XPCDaemonClient: DaemonClient, @unchecked Sendable { // NSXPCConnection is thread-safe
    private let connection: NSXPCConnection
    private let metadata: [String: String]

    public init(machServiceName: String = BuildIdentity.machServiceName, privileged: Bool = true,
                metadata: [String: String] = XPCDaemonClient.defaultMetadata()) {
        connection = NSXPCConnection(machServiceName: machServiceName, options: privileged ? .privileged : [])
        connection.remoteObjectInterface = NSXPCInterface(with: VChargeXPCProtocol.self)
        connection.resume()
        self.metadata = metadata
    }

    deinit { connection.invalidate() }

    /// Informational only (audit log). The daemon derives identity from the connection itself.
    public static func defaultMetadata() -> [String: String] {
        let env = ProcessInfo.processInfo.environment
        var m: [String: String] = [:]
        if let ssh = env["SSH_CONNECTION"]?.split(separator: " ").first { m["sshClient"] = String(ssh) }
        if let tty = ttyname(STDIN_FILENO) { m["tty"] = String(cString: tty) }
        return m
    }

    public func send(_ request: DaemonRequest) async throws -> DaemonResponse {
        let payload = try VChargeJSON.encoder().encode(request)
        let unreachable = DaemonFailure(.daemonUnreachable,
            "cannot reach the VibeCharge daemon (\(connection.serviceName ?? "?")). Is it installed and running? Try 'vcharge doctor'.")
        let data: Data = try await withCheckedThrowingContinuation { cont in
            let once = ResumeOnce(cont)
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in once.resume(throwing: unreachable) }
            guard let remote = proxy as? VChargeXPCProtocol else { once.resume(throwing: unreachable); return }
            remote.handle(payload, metadata: metadata) { once.resume(returning: $0) }
        }
        return try VChargeJSON.decoder().decode(DaemonResponse.self, from: data)
    }
}

/// Guards a continuation against double resumption (XPC can call both the reply and the error handler).
private final class ResumeOnce: @unchecked Sendable { // guarded by lock
    private var cont: CheckedContinuation<Data, Error>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<Data, Error>) { cont = c }
    func resume(returning d: Data) { take()?.resume(returning: d) }
    func resume(throwing e: Error) { take()?.resume(throwing: e) }
    private func take() -> CheckedContinuation<Data, Error>? { lock.withLock { defer { cont = nil }; return cont } }
}

/// Daemon side: accepts connections, optionally enforces a code-signing requirement on peers (PID §6.5),
/// and derives the caller's identity from the connection.
public final class XPCDaemonListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable { // immutable after init
    private let listener: NSXPCListener
    private let service: DaemonService
    /// e.g. `anchor apple generic and certificate leaf[subject.OU] = "<TEAMID>"`, generated at build time.
    /// nil = no peer signature check (development only; logged as a warning by the daemon).
    private let codeSigningRequirement: String?

    public init(machServiceName: String = BuildIdentity.machServiceName, service: DaemonService, codeSigningRequirement: String?) {
        self.listener = NSXPCListener(machServiceName: machServiceName)
        self.service = service
        self.codeSigningRequirement = codeSigningRequirement
        super.init()
        listener.delegate = self
    }

    public func resume() { listener.resume() }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if let req = codeSigningRequirement { connection.setCodeSigningRequirement(req) }
        let uid: UInt32 = connection.effectiveUserIdentifier
        connection.exportedInterface = NSXPCInterface(with: VChargeXPCProtocol.self)
        connection.exportedObject = Exported(service: service, uid: uid)
        connection.resume()
        return true
    }

    private final class Exported: NSObject, VChargeXPCProtocol, @unchecked Sendable { // immutable
        let service: DaemonService
        let uid: UInt32
        init(service: DaemonService, uid: UInt32) { self.service = service; self.uid = uid }

        func handle(_ request: Data, metadata: [String: String], withReply reply: @escaping @Sendable (Data) -> Void) {
            let caller = LocalAccounts.caller(uid: uid, sshClient: metadata["sshClient"], tty: metadata["tty"])
            let service = self.service
            Task { reply(await service.handle(data: request, caller: caller)) }
        }
    }
}
