// vcharge-smc-experiment: owner-approved SMC WRITE experiments E2 and E3 (docs/spike/REPORT.md).
//
//   vcharge-smc-experiment e2 [--seconds N] [--raise-limit]
//       CHIE = 08: does the Mac stop using the charger while plugged in? (discharge)
//       --raise-limit sets the macOS native limit to 100 % during the test so the charger is really in use,
//       and puts the old limit back at the very end.
//   vcharge-smc-experiment e3
//       ACLC = 04 / 03 / 00: does the MagSafe LED follow?
//   vcharge-smc-experiment restore
//       put back the values saved by an interrupted run (or the defaults CHIE=00, ACLC=00).
//
// Without --yes nothing is written: it checks the preconditions and prints the plan (no root needed).
// With --yes (as root) it writes, samples telemetry, and ALWAYS restores the original values: on normal exit, on
// errors, on Ctrl-C / SIGTERM / SIGHUP, and if the battery drops too far. Originals are saved first to a root-only
// state file so `restore` can put them back even after a crash.
//
// Output contains no serial numbers or identifiers (PID §14), so it can be pasted into docs/spike.
import Foundation
import IOKit.pwr_mgt
import VibeChargeCore
import VibeChargeHardware

// MARK: Arguments

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "help"
let confirmed = args.contains("--yes")
let raiseLimit = args.contains("--raise-limit")
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let e2Seconds = min(max(Int(value("--seconds") ?? "45") ?? 45, 10), 120) // hard cap: 2 minutes
let startFloorPercent = 25, abortFloorPercent = 20, maxDropPoints = 3, adapterInUseW = 3.0

let keyCHIE = SMCKey("CHIE"), keyACLC = SMCKey("ACLC")
/// The only SMC keys this tool may ever write, with the 1-byte values allowed for each (sourced, REPORT.md).
let allowedWrites: [String: Set<UInt8>] = ["CHIE": [0x00, 0x08], "ACLC": [0x00, 0x03, 0x04]]
/// Root-only location (/var/db is root:wheel 755), so no other user can plant or redirect the state file.
let stateFile = URL(fileURLWithPath: "/var/db/vcharge-smc-experiment.json")

// MARK: Output (also saved to build/spike/<name>-<time>.txt, owned by the invoking user)

final class Log: @unchecked Sendable { // guarded by lock
    static let shared = Log()
    private let lock = NSLock()
    private var lines: [String] = []
    func say(_ s: String) {
        lock.withLock { lines.append(s) }
        print(s); fflush(stdout)
    }
    func save(name: String) {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/spike")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name)-\(Self.stamp()).txt")
        let text = lock.withLock { lines.joined(separator: "\n") } + "\n"
        guard (try? Data(text.utf8).write(to: url)) != nil else { return }
        let env = ProcessInfo.processInfo.environment // under sudo: give the log back to the invoking user
        if let uid = env["SUDO_UID"].flatMap(UInt32.init), let gid = env["SUDO_GID"].flatMap(UInt32.init) {
            for p in [dir.deletingLastPathComponent().path, dir.path, url.path] { chown(p, uid, gid) }
        }
        print("log saved: build/spike/\(url.lastPathComponent)")
    }
    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }
}
func say(_ s: String) { Log.shared.say(s) }
func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }
func fail(_ s: String) -> Never { say("ABORT: \(s)"); exit(1) } // atexit restores anything changed

// MARK: Guarded writes and restore-on-every-exit

enum ExperimentError: Error { case stopping, notAllowed(String) }

/// Every write goes through here, under one lock. The original value is saved (memory + state file) before the
/// first write to a key. Once a restore for exit has started (`stopping`), further writes are refused, so a signal
/// can never be followed by a write that nothing undoes.
final class Guard: @unchecked Sendable { // guarded by lock
    static let shared = Guard()
    private let lock = NSLock()
    private var stopping = false
    private var smcOriginals: [(SMCKey, [UInt8])] = []
    private var nativeOriginal: Int?
    var smc: SMC?
    var native: NativeChargeLimit?

    func write(_ key: SMCKey, _ bytes: [UInt8]) throws {
        guard bytes.count == 1, allowedWrites[key.name]?.contains(bytes[0]) == true else {
            throw ExperimentError.notAllowed("\(key.name)=\(hex(bytes))")
        }
        try lock.withLock {
            guard !stopping, let smc else { throw ExperimentError.stopping }
            if !smcOriginals.contains(where: { $0.0 == key }) {
                smcOriginals.append((key, try smc.read(key).bytes))
                try saveState()
            }
            try smc.write(key, bytes: bytes)
        }
    }

    func setNativeLimit(_ percent: Int) throws {
        try lock.withLock {
            guard !stopping, let native else { throw ExperimentError.stopping }
            if nativeOriginal == nil { nativeOriginal = try native.currentLimit(); try saveState() }
            try native.setLimit(percent)
        }
    }

    private func saveState() throws {
        var json = Dictionary(uniqueKeysWithValues: smcOriginals.map { ($0.0.name, hex($0.1)) })
        if let n = nativeOriginal { json["MCL"] = String(n) }
        if json.isEmpty { try? FileManager.default.removeItem(at: stateFile); return }
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: stateFile, options: .atomic)
        chmod(stateFile.path, 0o600)
    }

    /// Puts the SMC keys back (not the native limit). Returns true when every read-back matches.
    @discardableResult func restoreSMC(_ reason: String) -> Bool { lock.withLock { restoreSMCLocked(reason) } }

    /// Puts the native limit back.
    @discardableResult func restoreNative(_ reason: String) -> Bool { lock.withLock { restoreNativeLocked(reason) } }

    /// Final restore for exit or signal: refuses all later writes, then restores everything.
    func restoreForExit(_ reason: String) {
        lock.withLock {
            stopping = true
            restoreSMCLocked(reason)
            restoreNativeLocked(reason)
        }
    }

    @discardableResult private func restoreSMCLocked(_ reason: String) -> Bool {
        guard let smc else { return smcOriginals.isEmpty }
        var failed: [(SMCKey, [UInt8])] = []
        for (key, bytes) in smcOriginals {
            do {
                try smc.write(key, bytes: bytes)
                let back = (try? smc.read(key).bytes) ?? []
                print("restore (\(reason)): \(key.name) = \(hex(bytes)), read-back \(hex(back))\(back == bytes ? "" : "  MISMATCH")")
                if back != bytes { failed.append((key, bytes)) }
            } catch {
                print("restore (\(reason)): \(key.name) FAILED: \(error). Run: sudo .build/release/vcharge-smc-experiment restore")
                failed.append((key, bytes))
            }
        }
        smcOriginals = failed
        try? saveState()
        fflush(stdout)
        return failed.isEmpty
    }

    @discardableResult private func restoreNativeLocked(_ reason: String) -> Bool {
        guard let n = nativeOriginal else { return true }
        guard let native else { return false }
        do {
            try native.setLimit(n)
            let back = try? native.currentLimit()
            print("restore (\(reason)): macOS charge limit = \(n)%, read-back \(back.map(String.init) ?? "?")%")
            if back == n { nativeOriginal = nil; try? saveState(); return true }
        } catch {
            print("restore (\(reason)): macOS charge limit FAILED: \(error). Set it back in System Settings → Battery.")
        }
        fflush(stdout)
        return false
    }
}

atexit { Guard.shared.restoreForExit("exit") }
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    src.setEventHandler {
        print("\nsignal \(sig): restoring before exit")
        Guard.shared.restoreForExit("signal")
        exit(130)
    }
    src.resume()
    signalSources.append(src)
}

// MARK: Telemetry

struct Sample {
    var phase: String
    var t: Int
    var key: String
    var telemetry: BatteryTelemetry?

    var adapterIn: Double? { telemetry?.power?.adapterInW }
    var row: String {
        let head = phase.padding(toLength: 10, withPad: " ", startingAt: 0) + String(format: " %4ds  ", t) + key
        guard let b = telemetry else { return "\(head)  (no battery telemetry)" }
        let p = b.power
        func w(_ v: Double?) -> String { v.map { String(format: "%6.1f", $0) } ?? "     -" }
        return head + String(format: "  %3d%%  plugged=%@  charging=%@  adapterIn=%@W  battery=%@W  load=%@W",
                             b.percent, b.externalConnected ? "yes" : "no ", b.isCharging ? "yes" : "no ",
                             w(p?.adapterInW), w(p?.batteryW ?? b.batteryPowerW), w(p?.systemLoadW))
    }
}
let reader = BatteryTelemetryReader()
func telemetry() -> BatteryTelemetry? { try? reader.read() }

// MARK: Shared preconditions

func openSMC() -> SMC {
    guard let smc = try? SMC() else { fail("cannot open the SMC") }
    return smc
}
func readKey(_ smc: SMC, _ key: SMCKey) -> SMCValue {
    guard let v = try? smc.read(key) else { fail("\(key.name) not readable on this Mac") }
    guard v.bytes.count == 1 else { fail("\(key.name) has \(v.bytes.count) bytes, expected 1; refusing to write") }
    return v
}
func otherControllersRunning() -> [String] {
    ["AlDente", "vchargd"].filter { name in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-xq", name]
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
func requireWriteMode() {
    guard confirmed else {
        say("\nDRY RUN: nothing was written. To run it: sudo .build/release/vcharge-smc-experiment \((args + ["--yes"]).joined(separator: " "))")
        exit(0)
    }
    guard geteuid() == 0 else { fail("SMC writes need root: sudo .build/release/vcharge-smc-experiment \(args.joined(separator: " "))") }
    let others = otherControllersRunning()
    guard others.isEmpty else { fail("quit \(others.joined(separator: ", ")) first, so nothing else changes these keys") }
    if FileManager.default.fileExists(atPath: stateFile.path) {
        fail("a previous run was interrupted; run `sudo .build/release/vcharge-smc-experiment restore` first")
    }
    SMCWriteGate.enable()
}
func pause(_ seconds: Int) { Thread.sleep(forTimeInterval: TimeInterval(seconds)) }

/// Keeps the Mac from idle-sleeping during the run (a closed lid still sleeps: keep it open).
func preventIdleSleep() -> IOPMAssertionID {
    var id: IOPMAssertionID = 0
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                IOPMAssertionLevel(kIOPMAssertionLevelOn), "VibeCharge SMC experiment" as CFString, &id)
    return id
}

// MARK: E2: adapter disable (discharge while plugged in)

func runE2() {
    let smc = openSMC()
    say("== E2: CHIE = 08 (adapter off) while plugged in, for \(e2Seconds) s, then restore")
    say("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    let original = readKey(smc, keyCHIE)
    say("CHIE before: type=\(original.type) value=[\(hex(original.bytes))]")
    guard original.bytes == [0x00] else { fail("CHIE is [\(hex(original.bytes))], not 00; run `restore` first") }
    guard let start = telemetry() else { fail("no battery telemetry (desktop Mac?)") }
    say("now:  \(Sample(phase: "", t: 0, key: "CHIE=00", telemetry: start).row)")
    guard start.externalConnected else { fail("plug in the charger first") }
    guard start.percent >= startFloorPercent else { fail("battery \(start.percent)% is below \(startFloorPercent)%; charge first") }
    let native = NativeChargeLimit()
    let nativeLimit = try? native?.currentLimit()
    if raiseLimit {
        guard native != nil, let nativeLimit else { fail("--raise-limit: the macOS native charge limit is not available") }
        say("--raise-limit: macOS charge limit \(nativeLimit)% → 100% during the test, back to \(nativeLimit)% at the end")
    } else if (start.power?.adapterInW ?? 0) < adapterInUseW {
        say("WARNING: the charger is supplying only \(String(format: "%.1f", start.power?.adapterInW ?? 0)) W right now"
            + (nativeLimit.map { " (battery \(start.percent)% vs macOS limit \($0)%: macOS may already be draining)" } ?? "")
            + ". The result would be inconclusive. Add --raise-limit, or wait until the charger is in use.")
    }
    say("plan: write 08, sample every 3 s for \(e2Seconds) s, write 00 back, sample 15 s more"
        + (raiseLimit ? ", then restore the macOS limit." : "."))
    say("stops early if the battery drops \(maxDropPoints) points or below \(abortFloorPercent)%. Keep the lid OPEN.")
    say("expected if it works: plugged=yes but adapterIn ≈ 0 W and battery ≈ −load W while CHIE=08.")
    requireWriteMode()

    let assertion = preventIdleSleep()
    defer { IOPMAssertionRelease(assertion) }
    Guard.shared.smc = smc
    Guard.shared.native = native

    if raiseLimit {
        do { try Guard.shared.setNativeLimit(100) } catch { fail("could not raise the macOS charge limit: \(error)") }
        say("macOS charge limit set to 100%; waiting up to 30 s for the charger to supply power…")
        var inUse = false
        for _ in 0..<10 {
            pause(3)
            if let t = telemetry(), (t.power?.adapterInW ?? 0) >= adapterInUseW { inUse = true; break }
        }
        guard inUse else { fail("the charger still supplies under \(adapterInUseW) W; the test would be inconclusive") }
    }

    var samples: [Sample] = []
    func sample(_ phase: String, _ t: Int) {
        let s = Sample(phase: phase, t: t, key: "CHIE=\(hex((try? smc.read(keyCHIE).bytes) ?? []))", telemetry: telemetry())
        samples.append(s); say(s.row)
    }
    sample("before", 0)
    do { try Guard.shared.write(keyCHIE, [0x08]) } catch { fail("write failed: \(error)") }
    say("wrote CHIE = 08")
    var t = 0
    while t < e2Seconds {
        pause(3); t += 3
        sample("adapterOff", t)
        if let p = samples.last?.telemetry?.percent, p < abortFloorPercent || start.percent - p >= maxDropPoints {
            say("battery dropped to \(p)%: stopping early"); break
        }
    }
    let restored = Guard.shared.restoreSMC("end of test")
    t = 0
    while t < 15 { pause(3); t += 3; sample("restored", t) } // native limit still raised, so the charger should resume
    let nativeRestored = raiseLimit ? Guard.shared.restoreNative("end of test") : true

    // Verdict: the adapter must have stopped supplying power while CHIE = 08 (ignoring the first two samples, as
    // telemetry lags a few seconds) and resumed after the restore.
    func adapter(_ phase: String) -> [Double] { samples.filter { $0.phase == phase }.compactMap(\.adapterIn) }
    let before = adapter("before").first ?? 0, during = adapter("adapterOff").dropFirst(2), after = adapter("restored").suffix(2)
    let cut = !during.isEmpty && during.allSatisfy { $0 < 1.0 }
    let resumed = after.contains { $0 >= 1.0 }
    say("\n== E2 result")
    say(String(format: "adapterIn before: %.1f W", before))
    say("adapter cut while CHIE=08: \(cut ? "YES" : "NO")   adapter back after restore: \(resumed ? "YES" : "NO")   "
        + "CHIE restored: \(restored ? "YES" : "NO")" + (raiseLimit ? "   macOS limit restored: \(nativeRestored ? "YES" : "NO")" : ""))
    if before < adapterInUseW { say("note: the charger supplied under \(adapterInUseW) W before the test, so the result is inconclusive") }
}

// MARK: E3: MagSafe LED

func runE3() {
    let smc = openSMC()
    say("== E3: ACLC (MagSafe LED): orange, green, system (00), then the original value")
    say("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    let original = readKey(smc, keyACLC)
    say("ACLC before: type=\(original.type) value=[\(hex(original.bytes))]")
    guard allowedWrites["ACLC"]!.contains(original.bytes[0]) else { fail("ACLC is [\(hex(original.bytes))]; unexpected, not touching it") }
    if let b = telemetry(), !b.externalConnected { fail("connect the MagSafe charger first (the LED is on the plug)") }
    let steps: [(UInt8, String)] = [(0x04, "ORANGE"), (0x03, "GREEN"), (0x00, "system control (reference: 'a guess')")]
    say("plan: \(steps.map { "\(String(format: "%02x", $0.0)) \($0.1)" }.joined(separator: " → ")), 10 s each, then back to [\(hex(original.bytes))].")
    say("watch the light on the MagSafe plug and note its colour at each step.")
    requireWriteMode()

    Guard.shared.smc = smc
    var releasedBySystem = false
    for (value, label) in steps {
        do { try Guard.shared.write(keyACLC, [value]) } catch { fail("write \(String(format: "%02x", value)) failed: \(error)") }
        say("\nNOW: ACLC = \(String(format: "%02x", value)), expect \(label). Look at the plug.")
        for t in stride(from: 2, through: 10, by: 2) {
            pause(2)
            let back = (try? smc.read(keyACLC).bytes) ?? []
            say("  \(t)s  read-back ACLC=\(hex(back))")
            if value == 0x00, back != [0x00] { releasedBySystem = true }
        }
    }
    let restored = Guard.shared.restoreSMC("end of test")
    say("\n== E3 result: ACLC restored to [\(hex(original.bytes))]: \(restored ? "YES" : "NO")")
    if releasedBySystem { say("note: after writing 00 the value changed by itself, so 00 hands the LED back to macOS") }
    say("Please report the colour you saw at each step. If the light no longer follows charging afterwards, run:")
    say("  sudo .build/release/vcharge-smc-experiment restore      (writes ACLC=00, system control)")
}

// MARK: restore

/// Reads the state file only if it is a regular, root-owned file that nobody else can write.
func trustedState() -> [String: String]? {
    var st = stat()
    guard lstat(stateFile.path, &st) == 0 else { return nil }
    guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == 0, st.st_mode & 0o022 == 0 else {
        say("ignoring \(stateFile.path): not a root-owned regular file")
        return nil
    }
    guard let data = try? Data(contentsOf: stateFile) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: String]
}

func runRestore() {
    guard geteuid() == 0 else { fail("needs root: sudo .build/release/vcharge-smc-experiment restore") }
    let smc = openSMC()
    SMCWriteGate.enable()
    var smcValues: [String: UInt8] = ["CHIE": 0x00, "ACLC": 0x00]
    var mcl: Int?
    if let saved = trustedState() {
        say("values saved by the interrupted run: \(saved.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        for (k, v) in saved {
            if k == "MCL" { mcl = Int(v); continue }
            guard let b = UInt8(v, radix: 16), allowedWrites[k]?.contains(b) == true else { say("skipping \(k)=\(v): not allowed"); continue }
            smcValues[k] = b
        }
    } else {
        say("no saved state; writing the defaults CHIE=00 (charger on) and ACLC=00 (LED under system control)")
    }
    for (k, b) in smcValues.sorted(by: { $0.key < $1.key }) {
        let key = SMCKey(k)
        do {
            try smc.write(key, bytes: [b])
            say("\(k) = \(String(format: "%02x", b)), read-back \(hex((try? smc.read(key).bytes) ?? []))")
        } catch { say("\(k): \(error)") }
    }
    if let mcl, let native = NativeChargeLimit() {
        if let allowed = try? native.availableLimits(), allowed.contains(mcl) {
            do { try native.setLimit(mcl); say("macOS charge limit = \(mcl)%") } catch { say("macOS charge limit: \(error)") }
        } else {
            say("skipping macOS charge limit \(mcl): not one of the supported values")
        }
    }
    try? FileManager.default.removeItem(at: stateFile)
}

// MARK: Main

switch command {
case "e2": runE2(); if confirmed { Log.shared.save(name: "e2") }
case "e3": runE3(); if confirmed { Log.shared.save(name: "e3") }
case "restore": runRestore()
default:
    print("""
    usage: vcharge-smc-experiment e2 [--seconds 10…120] [--raise-limit] [--yes]
           vcharge-smc-experiment e3 [--yes]
           vcharge-smc-experiment restore
    Without --yes: dry run (no writes, no root needed). With --yes: run as root; original values are always restored.
    """)
}
