import Foundation
import VibeChargeCore

/// Write authorisation without GUI prompts (PID §6.5).
public enum Authorizer {
    public static func check(_ request: DaemonRequest, caller: CallerInfo, settings: Settings) -> DaemonFailure? {
        guard request.isWrite else { return nil }
        if let denied = remoteRestriction(request, caller: caller) { return denied }
        if caller.uid == 0 { return nil }
        if settings.securityRequireSudo {
            return DaemonFailure(.permissionDenied, "permission denied: this Mac requires 'sudo vcharge …' for changes (security.require-sudo)")
        }
        if caller.isAdmin { return nil }
        if let name = caller.userName, settings.securityAllowedUsers.contains(name) { return nil }
        return DaemonFailure(.permissionDenied, "permission denied: changes require an administrator, root, or a user in security.allowed-users")
    }
}

extension Authorizer {
    /// HTTP API callers (PID §6.8, R11) may not change security or API settings, manage tokens, or reset the
    /// hardware: a leaked token must not be able to widen its own access or lock the owner out.
    static func remoteRestriction(_ request: DaemonRequest, caller: CallerInfo) -> DaemonFailure? {
        guard caller.userName?.hasPrefix("token:") == true else { return nil }
        func protected(_ key: String) -> Bool { key.hasPrefix("security.") || key.hasPrefix("api.") }
        let denied: Bool = switch request {
        case .configSet(let key, _): protected(key)
        case .configReset(let key): key.map(protected) ?? true
        case .configImport(let values, _): values.keys.contains(where: protected)
        case .apiTokenList, .apiTokenCreate, .apiTokenRevoke, .apiCertificate, .resetHardware: true
        default: false
        }
        return denied ? DaemonFailure(.permissionDenied, "permission denied: this change is not allowed over the HTTP API; use vcharge on the Mac") : nil
    }
}

/// Resolves user name and admin-group membership for a uid (used by transports, never trusted from clients).
public enum LocalAccounts {
    public static func userName(uid: UInt32) -> String? {
        guard let pw = getpwuid(uid) else { return nil }
        return String(cString: pw.pointee.pw_name)
    }

    public static func isAdmin(uid: UInt32) -> Bool {
        if uid == 0 { return true }
        guard let pw = getpwuid(uid), let admin = getgrnam("admin") else { return false }
        let adminGID = admin.pointee.gr_gid
        var count: Int32 = 64
        var groups = [Int32](repeating: 0, count: Int(count))
        let name = pw.pointee.pw_name!
        let baseGID = Int32(bitPattern: pw.pointee.pw_gid)
        if getgrouplist(name, baseGID, &groups, &count) == -1 {
            groups = [Int32](repeating: 0, count: Int(count))
            guard getgrouplist(name, baseGID, &groups, &count) != -1 else { return false }
        }
        return groups.prefix(Int(count)).contains(Int32(bitPattern: adminGID))
    }

    public static func caller(uid: UInt32, sshClient: String? = nil, tty: String? = nil) -> CallerInfo {
        CallerInfo(uid: uid, userName: userName(uid: uid), isAdmin: isAdmin(uid: uid), sshClient: sshClient, tty: tty)
    }
}
