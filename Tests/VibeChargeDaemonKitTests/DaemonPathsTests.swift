import Foundation
import Testing
@testable import VibeChargeDaemonKit

@Suite("Executing files as root")
struct DaemonPathsTests {
    typealias O = DaemonPaths.FileOwnership
    static let script = "/Applications/VibeCharge.app/Contents/Resources/uninstall.sh"
    static let dir = UInt16(S_IFDIR), reg = UInt16(S_IFREG), link = UInt16(S_IFLNK)

    /// A pkg install: /Applications is root:admin 775, everything below it root:wheel 755.
    static func pkgInstall() -> [String: O] {
        [
            "/": O(uid: 0, gid: 0, mode: dir | 0o755),
            "/Applications": O(uid: 0, gid: 80, mode: dir | 0o775),
            "/Applications/VibeCharge.app": O(uid: 0, gid: 0, mode: dir | 0o755),
            "/Applications/VibeCharge.app/Contents": O(uid: 0, gid: 0, mode: dir | 0o755),
            "/Applications/VibeCharge.app/Contents/Resources": O(uid: 0, gid: 0, mode: dir | 0o755),
            script: O(uid: 0, gid: 0, mode: 0o100755),
        ]
    }

    static func check(_ table: [String: O]) -> Bool {
        DaemonPaths.pathSafeToExecuteAsRoot(URL(fileURLWithPath: script), ownership: { table[$0] }, resolve: { $0 }) != nil
    }

    @Test func pkgInstalledScriptIsAccepted() {
        #expect(Self.check(Self.pkgInstall()))
    }

    @Test("Anything a non-admin user could replace is refused", arguments: [
        (script, O(uid: 501, gid: 20, mode: reg | 0o755)),                             // user-owned script
        (script, O(uid: 0, gid: 0, mode: reg | 0o775)),                                // group-writable script
        (script, O(uid: 0, gid: 0, mode: link | 0o755)),                               // symlink, not a file
        ("/Applications/VibeCharge.app", O(uid: 501, gid: 80, mode: dir | 0o755)),     // drag-installed app
        ("/Applications/VibeCharge.app", O(uid: 0, gid: 0, mode: link | 0o755)),       // symlinked folder
        ("/Applications/VibeCharge.app/Contents/Resources", O(uid: 0, gid: 20, mode: dir | 0o775)), // staff-writable
        ("/Applications", O(uid: 0, gid: 80, mode: dir | 0o777)),                      // world-writable ancestor
    ])
    func replaceablePathsAreRefused(path: String, ownership: O) {
        var t = Self.pkgInstall()
        t[path] = ownership
        #expect(!Self.check(t))
    }

    @Test func missingFileIsRefused() {
        var t = Self.pkgInstall()
        t[Self.script] = nil
        #expect(!Self.check(t))
    }

    @Test func userTempFileIsRefusedOnRealFilesystem() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vc-\(UUID().uuidString).sh")
        try Data("#!/bin/sh\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(DaemonPaths.pathSafeToExecuteAsRoot(url) == nil)
        #expect(DaemonPaths.pathSafeToExecuteAsRoot(URL(fileURLWithPath: "/bin/sh"))?.path == "/bin/sh")
    }

    @Test func symlinkIsResolvedAndTheCanonicalPathReturned() throws {
        // /etc is a symlink to /private/etc; /etc/hosts is a root-owned 644 file.
        let path = try #require(DaemonPaths.pathSafeToExecuteAsRoot(URL(fileURLWithPath: "/etc/hosts")))
        #expect(path.path == "/private/etc/hosts")
    }
}
