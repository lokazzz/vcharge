import Darwin
import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeSystem

/// TEST-ONLY sampler returning scripted samples.
private final class ScriptedSampler: ProcessSampling, @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var script: [[ProcessSample]]
    init(_ script: [[ProcessSample]]) { self.script = script }
    func sample() -> [ProcessSample] { lock.withLock { script.count > 1 ? script.removeFirst() : script[0] } }
    func identity(forPath path: String?, pid: Int32) -> ProcessIdentity {
        guard let path else { return ProcessIdentity(name: "pid \(pid)", bundleID: nil, appPath: nil, mainExecutablePath: nil) }
        if let app = EnergyMath.outermostApp(path) {
            let name = ((app as NSString).lastPathComponent as NSString).deletingPathExtension
            return ProcessIdentity(name: name, bundleID: "com.example.\(name.lowercased())", appPath: app,
                                   mainExecutablePath: "\(app)/Contents/MacOS/\(name)")
        }
        return ProcessIdentity(name: (path as NSString).lastPathComponent, bundleID: nil, appPath: nil, mainExecutablePath: nil)
    }
}

private final class StepClock: @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    func read() -> Date { lock.withLock { now } }
    func advance(_ s: Double) { lock.withLock { now += s } }
}

private let gj: UInt64 = 1_000_000_000 // 1 J in nJ
private let editor = "/Applications/Editor.app/Contents/MacOS/Editor"
private let editorHelper = "/Applications/Editor.app/Contents/Frameworks/Editor Helper.app/Contents/MacOS/Editor Helper"
private let daemon = "/usr/libexec/exampled"

@Suite("EnergyMath")
struct EnergyMathTests {
    @Test("watts = Δ nJ / 1e9 / interval; new and reused pids are skipped; zero interval gives nothing")
    func watts() {
        let prev: [Int32: UInt64] = [1: 10 * gj, 2: 50 * gj]
        let cur = [ProcessSample(pid: 1, energyNJ: 30 * gj, path: nil),
                   ProcessSample(pid: 2, energyNJ: 1 * gj, path: nil),   // counter went down: new process
                   ProcessSample(pid: 3, energyNJ: 99 * gj, path: nil)]  // no previous sample
        #expect(EnergyMath.watts(previous: prev, current: cur, interval: 4) == [1: 5])
        #expect(EnergyMath.watts(previous: prev, current: cur, interval: 0).isEmpty)
    }

    @Test("outermost .app")
    func outermost() {
        #expect(EnergyMath.outermostApp(editorHelper) == "/Applications/Editor.app")
        #expect(EnergyMath.outermostApp(daemon) == nil)
    }

    @Test("thresholds", arguments: [(AppsThreshold.low, 1.0), (.medium, 5.0), (.high, 15.0)])
    func thresholds(t: AppsThreshold, w: Double) {
        #expect(EnergyThresholds.default.minimum(for: t) == w)
        #expect(EnergyThresholds(low: 0.5, medium: 2, high: 3).minimum(for: .high) == 3)
    }
}

@Suite("ProcessEnergyMonitor")
struct EnergyMonitorTests {
    private func monitor(_ script: [[ProcessSample]], clock: StepClock) -> ProcessEnergyMonitor {
        ProcessEnergyMonitor(sampler: ScriptedSampler(script), initialWindow: 0, minimumInterval: 0.5, clock: { clock.read() })
    }

    @Test("helpers are summed into their app; threshold and background filter apply")
    func grouping() async {
        let clock = StepClock()
        let first = [ProcessSample(pid: 10, energyNJ: 0, path: editor), ProcessSample(pid: 11, energyNJ: 0, path: editorHelper),
                     ProcessSample(pid: 20, energyNJ: 0, path: daemon), ProcessSample(pid: 30, energyNJ: 0, path: "/Applications/Idle.app/Contents/MacOS/Idle")]
        let second = [ProcessSample(pid: 10, energyNJ: 4 * gj, path: editor), ProcessSample(pid: 11, energyNJ: 8 * gj, path: editorHelper),
                      ProcessSample(pid: 20, energyNJ: 40 * gj, path: daemon), ProcessSample(pid: 30, energyNJ: 1 * gj, path: "/Applications/Idle.app/Contents/MacOS/Idle")]
        let m = monitor([first, second], clock: clock)
        // First call: baseline only (initialWindow 0 < minimumInterval) → nothing yet.
        #expect(await m.apps(threshold: .low, includeBackground: true).isEmpty)
        clock.advance(2)
        let apps = await m.apps(threshold: .medium, includeBackground: false)
        #expect(apps == [EnergyApp(pid: 10, name: "Editor", bundleID: "com.example.editor", energyImpact: 6, isBackground: false)])
        let all = await m.apps(threshold: .low, includeBackground: true) // within minimumInterval: same interval reused
        #expect(all.map(\.name) == ["exampled", "Editor"])
        #expect(all.first?.isBackground == true)
        #expect(all.first?.energyImpact == 20)
    }

    @Test("exited processes are pruned and reused pids start over")
    func pruning() async {
        let clock = StepClock()
        let a = [ProcessSample(pid: 5, energyNJ: 10 * gj, path: daemon)]
        let b = [ProcessSample(pid: 6, energyNJ: 10 * gj, path: daemon)]
        let c = [ProcessSample(pid: 5, energyNJ: 20 * gj, path: daemon), ProcessSample(pid: 6, energyNJ: 12 * gj, path: daemon)]
        let m = monitor([a, b, c], clock: clock)
        _ = await m.processWatts()
        clock.advance(1)
        #expect(await m.processWatts().isEmpty) // pid 5 vanished, pid 6 new
        clock.advance(1)
        #expect(await m.processWatts() == [6: 2])   // pid 5 is new again (pruned), so only pid 6 counts
    }

    @Test("smoke: sampling this process returns a non-negative value")
    func smoke() async {
        let before = LibprocSampler.energy(getpid())
        #expect(before != nil)
        var x = 0.0
        let start = Date()
        while Date().timeIntervalSince(start) < 0.3 { x += sin(x) + 1 }
        let after = LibprocSampler.energy(getpid())
        #expect(x > 0)
        if let before, let after { #expect(after >= before) } // rose on the reference machine; may stay flat in VMs
        let path = LibprocSampler.path(getpid())
        #expect(path != nil)
        let m = ProcessEnergyMonitor(initialWindow: 0.2, minimumInterval: 0.1)
        let watts = await m.processWatts()
        if let mine = watts[getpid()] { #expect(mine >= 0) }
        #expect(watts.values.allSatisfy { $0 >= 0 })
        _ = await m.apps(threshold: .high, includeBackground: true)
    }
}
