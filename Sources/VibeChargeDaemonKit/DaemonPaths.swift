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
}
