import Foundation
import IOKit.pwr_mgt
import Testing
@testable import VibeChargeSystem

private final class FakeAssertions: @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var next: IOPMAssertionID = 1
    private(set) var created: [(String, String)] = []
    private(set) var released: [IOPMAssertionID] = []
    var api: PowerAssertionAPI {
        PowerAssertionAPI(create: { t, n in self.lock.withLock { self.created.append((t, n)); defer { self.next += 1 }; return self.next } },
                          release: { id in self.lock.withLock { self.released.append(id) } })
    }
    var createdTypes: [String] { lock.withLock { created.map(\.0) } }
    var releasedIDs: [IOPMAssertionID] { lock.withLock { released } }
}

@Suite("IOKitSleepAssertions")
struct SleepAssertionTests {
    @Test("idempotent on/off with an injected API")
    func idempotent() async {
        let fake = FakeAssertions()
        let a = IOKitSleepAssertions(api: fake.api)
        await a.setPreventSystemSleep(true, reason: "discharging")
        await a.setPreventSystemSleep(true, reason: "discharging")
        #expect(await a.isPreventingSystemSleep)
        await a.setPreventDisplaySleep(true, reason: "x")
        await a.setPreventSystemSleep(false, reason: "")
        await a.setPreventSystemSleep(false, reason: "")
        #expect(!(await a.isPreventingSystemSleep))
        #expect(fake.createdTypes == ["PreventSystemSleep", "PreventUserIdleDisplaySleep"])
        #expect(fake.releasedIDs == [1])
        await a.setPreventDisplaySleep(false, reason: "")
        #expect(fake.releasedIDs == [1, 2])
    }

    @Test("deinit releases held assertions")
    func deinitReleases() async {
        let fake = FakeAssertions()
        do {
            let a = IOKitSleepAssertions(api: fake.api)
            await a.setPreventSystemSleep(true, reason: "r")
        }
        #expect(fake.releasedIDs == [1])
    }

    @Test("real IOPM assertion: create, visible in pmset, release")
    func real() async throws {
        let a = IOKitSleepAssertions()
        let reason = "test \(UUID().uuidString.prefix(8))"
        await a.setPreventSystemSleep(true, reason: reason)
        #expect(await a.isPreventingSystemSleep)
        let listed = pmsetAssertions()
        await a.setPreventSystemSleep(false, reason: reason)
        #expect(!(await a.isPreventingSystemSleep))
        if let listed { #expect(listed.contains(IOKitSleepAssertions.assertionName(reason))) }
        if let after = pmsetAssertions() { #expect(!after.contains(IOKitSleepAssertions.assertionName(reason))) }
    }

    /// Read-only `pmset -g assertions`.
    private func pmsetAssertions() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "assertions"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
