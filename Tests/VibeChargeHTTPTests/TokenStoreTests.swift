import CryptoKit
import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeHTTP

@Suite("Token store")
struct TokenStoreTests {
    private func mode(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    @Test func createReturnsPrefixedRandomTokenAndStoresOnlyHash() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("api/tokens.json")
        let store = try TokenStore(fileURL: file)
        let token = try await store.create(name: "homeassistant", readOnly: true)

        #expect(token.hasPrefix("vct_"))
        let secret = token.dropFirst(4)
        #expect(secret.count == 43, "32 bytes base64url without padding")
        #expect(secret.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })

        let contents = try String(contentsOf: file, encoding: .utf8)
        #expect(!contents.contains(String(secret)))
        let hex = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(contents.contains(hex))
        #expect(try mode(file) == 0o600)

        let other = try await store.create(name: "dashboard", readOnly: false)
        #expect(other != token)
    }

    @Test func verifyListRoundTripAndRevoke() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tokens.json")
        let store = try TokenStore(fileURL: file)
        let ro = try await store.create(name: "homeassistant", readOnly: true)
        let rw = try await store.create(name: "admin", readOnly: false)

        #expect(await store.verify(ro)?.name == "homeassistant")
        #expect(await store.verify(ro)?.readOnly == true)
        #expect(await store.verify(rw)?.readOnly == false)
        #expect(await store.verify("vct_wrong") == nil)
        #expect(await store.verify(ro + "x") == nil)
        #expect(await store.verify("") == nil)

        let names = await store.list().map(\.name)
        #expect(names == ["homeassistant", "admin"])

        // A fresh instance reads the same file.
        let reloaded = try TokenStore(fileURL: file)
        #expect(await reloaded.verify(rw)?.name == "admin")

        try await reloaded.revoke(name: "admin")
        #expect(await reloaded.verify(rw) == nil)
        #expect(await reloaded.verify(ro) != nil)
        #expect(try mode(file) == 0o600, "mode survives rewrite")
        #expect(try await TokenStore(fileURL: file).list().map(\.name) == ["homeassistant"])

        await #expect(throws: TokenStore.TokenError.notFound("admin")) { try await reloaded.revoke(name: "admin") }
    }

    @Test func rejectsInvalidAndDuplicateNames() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TokenStore(fileURL: dir.appendingPathComponent("tokens.json"))
        _ = try await store.create(name: "ha", readOnly: true)
        await #expect(throws: TokenStore.TokenError.duplicateName("ha")) { try await store.create(name: "ha", readOnly: false) }
        for bad in ["", "has space", "a/b", "tab\t", String(repeating: "x", count: 65), "ümlaut"] {
            await #expect(throws: TokenStore.TokenError.invalidName(bad)) { try await store.create(name: bad, readOnly: true) }
        }
    }

    @Test func conformsToAPITokenManaging() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Locked(Date(timeIntervalSince1970: 1_800_000_000))
        let store = try TokenStore(fileURL: dir.appendingPathComponent("tokens.json"),
                                   certificateFingerprint: { "AA:BB" }, now: { clock.withLock { $0 } })
        let manager: any APITokenManaging = store
        let token = try await manager.create(name: "ha", readOnly: true)
        #expect(await manager.list() == [APITokenInfo(name: "ha", readOnly: true, created: Date(timeIntervalSince1970: 1_800_000_000))])
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_800_000_060) }
        _ = await store.verify(token)
        #expect(await manager.list().first?.lastUsed == Date(timeIntervalSince1970: 1_800_000_060))
        #expect(await manager.certificateFingerprint() == "AA:BB")
        try await manager.revoke(name: "ha")
        #expect(await manager.list().isEmpty)
    }

    @Test func corruptFileThrows() throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tokens.json")
        try Data("not json".utf8).write(to: file)
        #expect(throws: TokenStore.TokenError.self) { try TokenStore(fileURL: file) }
    }

    @Test func missingFileIsEmptyStore() async throws {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TokenStore(fileURL: dir.appendingPathComponent("none.json"))
        #expect(await store.list().isEmpty)
    }
}
