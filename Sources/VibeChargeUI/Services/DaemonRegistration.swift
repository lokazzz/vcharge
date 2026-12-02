import Foundation
import ServiceManagement

/// Registration state of the embedded LaunchDaemon (`SMAppService.daemon`, macOS 13).
public enum DaemonRegistrationStatus: Equatable, Sendable {
    /// Not running from an app bundle with `VCDaemonPlistName` (e.g. `swift run`): nothing to register.
    case unavailable(String)
    /// Installed by the .pkg as a classic `/Library/LaunchDaemons` plist; the app must not register it.
    case installedByPackage
    case notRegistered
    case enabled
    /// Registered, but the user must allow it in System Settings → General → Login Items.
    case requiresApproval
    /// The plist named by `VCDaemonPlistName` is missing from Contents/Library/LaunchDaemons.
    case notFound

    public var title: String {
        switch self {
        case .unavailable: "Not available"
        case .installedByPackage: "Installed by the installer package"
        case .notRegistered: "Not registered"
        case .enabled: "Enabled"
        case .requiresApproval: "Needs approval in Login Items"
        case .notFound: "Daemon missing from the app bundle"
        }
    }
}

/// The parts of `SMAppService` the app uses, so tests can substitute it.
public protocol DaemonServiceHandle: Sendable {
    var smStatus: SMAppService.Status { get }
    func register() throws
    func unregister(completion: @escaping @Sendable (Error?) -> Void)
}

/// Stores only the plist name (SMAppService is not Sendable) and builds the service on demand.
struct SystemDaemonServiceHandle: DaemonServiceHandle {
    let plistName: String
    private var service: SMAppService { SMAppService.daemon(plistName: plistName) }
    var smStatus: SMAppService.Status { service.status }
    func register() throws { try service.register() }
    func unregister(completion: @escaping @Sendable (Error?) -> Void) { service.unregister(completionHandler: completion) }
}

/// Registers / unregisters the daemon embedded in the app bundle. Reads `VCDaemonPlistName` and
/// `VCMachServiceName` from Info.plist (written by Packaging/build-app.sh).
public struct DaemonRegistration: Sendable {
    public let plistName: String?
    public let machServiceName: String?
    private let handle: (any DaemonServiceHandle)?
    private let fileExists: @Sendable (String) -> Bool
    private let openLoginItems: @Sendable () -> Void

    public static let plistNameKey = "VCDaemonPlistName"
    public static let machServiceKey = "VCMachServiceName"

    public init(plistName: String?, machServiceName: String?, handle: (any DaemonServiceHandle)?,
                fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                openLoginItems: @escaping @Sendable () -> Void = { SMAppService.openSystemSettingsLoginItems() }) {
        self.plistName = plistName
        self.machServiceName = machServiceName
        self.handle = handle
        self.fileExists = fileExists
        self.openLoginItems = openLoginItems
    }

    /// From the running app's Info.plist.
    public static func live(bundle: Bundle = .main) -> DaemonRegistration {
        let plist = bundle.object(forInfoDictionaryKey: plistNameKey) as? String
        let mach = bundle.object(forInfoDictionaryKey: machServiceKey) as? String
        let inBundle = bundle.bundleURL.pathExtension == "app"
        let handle: (any DaemonServiceHandle)? = (inBundle && plist?.isEmpty == false)
            ? SystemDaemonServiceHandle(plistName: plist!) : nil
        return DaemonRegistration(plistName: plist, machServiceName: mach, handle: handle)
    }

    /// `/Library/LaunchDaemons/<VCMachServiceName>.plist`, present after a .pkg install.
    public var packageInstalledPlistPath: String? {
        machServiceName.flatMap { $0.isEmpty ? nil : "/Library/LaunchDaemons/\($0).plist" }
    }

    public var isInstalledByPackage: Bool { packageInstalledPlistPath.map(fileExists) ?? false }

    public var status: DaemonRegistrationStatus {
        if isInstalledByPackage { return .installedByPackage }
        guard let handle else { return .unavailable("VibeCharge is not running from its app bundle, so the background service can't be registered.") }
        switch handle.smStatus {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        case .notRegistered: return .notRegistered
        @unknown default: return .notRegistered
        }
    }

    /// Launch-time registration: only when not installed by the pkg and not yet registered.
    public var shouldRegisterAtLaunch: Bool { status == .notRegistered }

    /// Registers the daemon. Never registers over a pkg-installed daemon.
    @discardableResult
    public func register() throws -> DaemonRegistrationStatus {
        guard !isInstalledByPackage, let handle else { return status }
        try handle.register()
        return status
    }

    public func openSystemSettingsLoginItems() { openLoginItems() }

    /// Unregisters synchronously with a timeout (used by `VibeChargeApp --unregister-daemon`).
    /// Returns a process exit code: 0 = unregistered or nothing to do, 1 = failed / timed out.
    public func unregisterBlocking(timeout: TimeInterval = 12, log: (String) -> Void = { _ in }) -> Int32 {
        guard let handle else {
            log("no embedded daemon to unregister (not running from the app bundle)")
            return 0
        }
        if handle.smStatus == .notRegistered || handle.smStatus == .notFound {
            log("daemon is not registered")
            return 0
        }
        // Spin the run loop instead of blocking: the completion may be delivered on the main queue.
        let box = ErrorBox()
        handle.unregister { error in box.finish(error) }
        let deadline = Date().addingTimeInterval(timeout)
        while !box.isDone && Date() < deadline {
            RunLoop.current.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.05)))
        }
        guard box.isDone else {
            log("timed out unregistering the daemon")
            return 1
        }
        if let error = box.get() {
            log("unregister failed: \(error.localizedDescription)")
            return 1
        }
        log("daemon unregistered")
        return 0
    }
}

private final class ErrorBox: @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var error: Error?
    private var done = false
    func finish(_ e: Error?) { lock.withLock { error = e; done = true } }
    var isDone: Bool { lock.withLock { done } }
    func get() -> Error? { lock.withLock { error } }
}

/// Observable wrapper for Settings → General.
@MainActor
public final class DaemonRegistrationModel: ObservableObject {
    @Published public private(set) var status: DaemonRegistrationStatus
    @Published public private(set) var lastError: String?
    public let registration: DaemonRegistration

    public init(registration: DaemonRegistration) {
        self.registration = registration
        self.status = registration.status
    }

    public func refresh() { status = registration.status }

    public func register() {
        do {
            status = try registration.register()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            status = registration.status
        }
    }

    /// Called once at launch.
    public func registerIfNeeded() {
        if registration.shouldRegisterAtLaunch { register() } else { refresh() }
    }

    public func openLoginItems() { registration.openSystemSettingsLoginItems() }
}
