import Foundation

/// System-wide locations owned by the root daemon.
public enum DaemonPaths {
    public static let supportDirectory = URL(fileURLWithPath: "/Library/Application Support/VibeCharge")
    public static var config: URL { supportDirectory.appendingPathComponent("config.json") }
    public static var schedule: URL { supportDirectory.appendingPathComponent("schedule.json") }
    public static var history: URL { supportDirectory.appendingPathComponent("history.sqlite") }
    public static var apiTokens: URL { supportDirectory.appendingPathComponent("api-tokens.json") }
    public static var tlsDirectory: URL { supportDirectory.appendingPathComponent("tls") }
    /// Presence enables hardware writes without a command-line flag (needed for SMAppService installs, whose plist
    /// is sealed by the code signature). Only honoured when owned by root and not writable by others.
    public static var writesEnabledMarker: URL { supportDirectory.appendingPathComponent("enable-writes") }

    public static func writesEnabledByMarker(_ url: URL = writesEnabledMarker) -> Bool {
        isRootOwnedAndProtected(url)
    }

    /// True when `url` is owned by root and not writable by group or others. Used before trusting a file
    /// (marker) or executing one (a script in the app bundle) from the root daemon.
    public static func isRootOwnedAndProtected(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.ownerAccountID] as? NSNumber)?.intValue == 0,
              let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue else { return false }
        return perms & 0o022 == 0
    }

    /// Owner, group and mode of a path, without following a final symlink.
    public struct FileOwnership: Sendable, Equatable {
        public var uid: UInt32, gid: UInt32, mode: UInt16
        public init(uid: UInt32, gid: UInt32, mode: UInt16) { self.uid = uid; self.gid = gid; self.mode = mode }
    }

    public static func lstatOwnership(_ path: String) -> FileOwnership? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return FileOwnership(uid: st.st_uid, gid: st.st_gid, mode: UInt16(st.st_mode))
    }

    /// True when only root (or an administrator, who can become root anyway) could have written `url` or swapped
    /// any directory on its path, so root may execute it. Symlinks are resolved first.
    /// - The file must be owned by root and writable by nobody else.
    /// - Every ancestor directory must be owned by root and not world-writable; group-write is accepted only
    ///   for `wheel` (0) and `admin` (80), as on `/Applications`.
    public static func isSafeToExecuteAsRoot(_ url: URL,
                                             ownership: (String) -> FileOwnership? = lstatOwnership) -> Bool {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasPrefix("/"), let file = ownership(resolved),
              file.uid == 0, file.mode & 0o022 == 0 else { return false }
        var dir = (resolved as NSString).deletingLastPathComponent
        while true {
            guard let d = ownership(dir), d.uid == 0, d.mode & 0o002 == 0,
                  d.mode & 0o020 == 0 || d.gid == 0 || d.gid == 80 else { return false }
            if dir == "/" { return true }
            dir = (dir as NSString).deletingLastPathComponent
        }
    }
}
