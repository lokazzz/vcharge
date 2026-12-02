import Foundation
import ServiceManagement
import Testing
@testable import VibeChargeUI

final class FakeServiceHandle: DaemonServiceHandle, @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var _status: SMAppService.Status
    private var _registerCalls = 0
    private var _unregisterCalls = 0
    let unregisterError: Error?
    let respond: Bool
    let onMain: Bool

    init(status: SMAppService.Status, unregisterError: Error? = nil, respond: Bool = true, onMain: Bool = false) {
        _status = status; self.unregisterError = unregisterError; self.respond = respond; self.onMain = onMain
    }
    var smStatus: SMAppService.Status { lock.withLock { _status } }
    var registerCalls: Int { lock.withLock { _registerCalls } }
    var unregisterCalls: Int { lock.withLock { _unregisterCalls } }
    func register() throws { lock.withLock { _registerCalls += 1; _status = .requiresApproval } }
    func unregister(completion: @escaping @Sendable (Error?) -> Void) {
        lock.withLock { _unregisterCalls += 1 }
        guard respond else { return }
        let e = unregisterError
        (onMain ? DispatchQueue.main : DispatchQueue.global()).async { completion(e) }
    }
}

@Suite("Daemon registration")
struct DaemonRegistrationTests {
    func reg(_ h: FakeServiceHandle?, pkgInstalled: Bool = false) -> DaemonRegistration {
        DaemonRegistration(plistName: "com.example.vibecharge.daemon.plist", machServiceName: "com.example.vibecharge.daemon",
                           handle: h, fileExists: { path in pkgInstalled && path == "/Library/LaunchDaemons/com.example.vibecharge.daemon.plist" },
                           openLoginItems: {})
    }

    @Test func statusMapping() {
        #expect(reg(FakeServiceHandle(status: .enabled)).status == .enabled)
        #expect(reg(FakeServiceHandle(status: .requiresApproval)).status == .requiresApproval)
        #expect(reg(FakeServiceHandle(status: .notRegistered)).status == .notRegistered)
        #expect(reg(FakeServiceHandle(status: .notFound)).status == .notFound)
        if case .unavailable = reg(nil).status {} else { Issue.record("expected unavailable without a bundle") }
    }

    @Test func registersAtLaunchOnlyWhenNeeded() throws {
        let h = FakeServiceHandle(status: .notRegistered)
        let r = reg(h)
        #expect(r.shouldRegisterAtLaunch)
        #expect(try r.register() == .requiresApproval)
        #expect(h.registerCalls == 1)
        #expect(!reg(FakeServiceHandle(status: .enabled)).shouldRegisterAtLaunch)
    }

    @Test func neverRegistersOverPackageInstall() throws {
        let h = FakeServiceHandle(status: .notRegistered)
        let r = reg(h, pkgInstalled: true)
        #expect(r.status == .installedByPackage)
        #expect(!r.shouldRegisterAtLaunch)
        #expect(try r.register() == .installedByPackage)
        #expect(h.registerCalls == 0)
    }

    @Test func unregisterBlocking() {
        let ok = FakeServiceHandle(status: .enabled)
        #expect(reg(ok).unregisterBlocking(timeout: 2) == 0)
        #expect(ok.unregisterCalls == 1)
        struct Failure: Error {}
        #expect(reg(FakeServiceHandle(status: .enabled, unregisterError: Failure())).unregisterBlocking(timeout: 2) == 1)
        #expect(reg(FakeServiceHandle(status: .enabled, respond: false)).unregisterBlocking(timeout: 0.2) == 1)
        let idle = FakeServiceHandle(status: .notRegistered)
        #expect(reg(idle).unregisterBlocking(timeout: 2) == 0)
        #expect(idle.unregisterCalls == 0)
        #expect(reg(nil).unregisterBlocking(timeout: 2) == 0)
    }

    /// A completion delivered on the main queue must not deadlock the waiting caller. (`--unregister-daemon` waits on
    /// the main thread at top level, where spinning the run loop drains the main queue; a test body already runs
    /// inside a main-queue job, so this test waits from a background thread instead.)
    @Test func unregisterCompletionOnMainQueue() {
        let h = FakeServiceHandle(status: .enabled, onMain: true)
        let start = Date()
        #expect(reg(h).unregisterBlocking(timeout: 5) == 0)
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test @MainActor func modelRegistersIfNeeded() {
        let h = FakeServiceHandle(status: .notRegistered)
        let m = DaemonRegistrationModel(registration: reg(h))
        m.registerIfNeeded()
        #expect(m.status == .requiresApproval)
        m.registerIfNeeded()
        #expect(h.registerCalls == 1)
    }
}
