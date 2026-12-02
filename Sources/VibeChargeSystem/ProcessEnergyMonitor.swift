import Darwin
import Foundation
import VibeChargeCore

/// One process's cumulative energy counter at a point in time.
public struct ProcessSample: Sendable, Equatable {
    public var pid: Int32
    /// `ri_energy_nj` from `proc_pid_rusage(RUSAGE_INFO_V6)`, nanojoules since the process started.
    public var energyNJ: UInt64
    /// Executable path (`proc_pidpath`), nil when unavailable.
    public var path: String?
    public init(pid: Int32, energyNJ: UInt64, path: String?) { self.pid = pid; self.energyNJ = energyNJ; self.path = path }
}

/// How a process is shown.
public struct ProcessIdentity: Sendable, Equatable {
    public var name: String
    public var bundleID: String?
    /// Path of the outermost enclosing `.app`, used to group an app's helper processes.
    public var appPath: String?
    /// Path of the app's main executable (its process gets the app's pid).
    public var mainExecutablePath: String?
    public var isBackground: Bool { appPath == nil }
    public init(name: String, bundleID: String?, appPath: String?, mainExecutablePath: String?) {
        self.name = name; self.bundleID = bundleID; self.appPath = appPath; self.mainExecutablePath = mainExecutablePath
    }
}

public protocol ProcessSampling: Sendable {
    func sample() -> [ProcessSample]
    func identity(forPath path: String?, pid: Int32) -> ProcessIdentity
}

/// Energy impact thresholds in watts (average power of the process over the sampling interval).
/// The scale is our own, not Activity Monitor's "Energy Impact" unit; the defaults were picked so "medium"
/// lists apps that noticeably shorten battery life on a laptop. Tunable.
public struct EnergyThresholds: Sendable, Equatable {
    public var low: Double
    public var medium: Double
    public var high: Double
    public init(low: Double = 1, medium: Double = 5, high: Double = 15) { self.low = low; self.medium = medium; self.high = high }
    public static let `default` = EnergyThresholds()

    public func minimum(for threshold: AppsThreshold) -> Double {
        switch threshold { case .low: low; case .medium: medium; case .high: high }
    }
}

/// Pure energy arithmetic, separate from sampling so it is unit-tested with injected samples.
public enum EnergyMath {
    /// Average watts per pid between two samples. Processes without a previous sample, or whose counter went
    /// down (pid reused by a new process), are left out until the next interval. Non-positive intervals give [:].
    public static func watts(previous: [Int32: UInt64], current: [ProcessSample], interval: TimeInterval) -> [Int32: Double] {
        guard interval > 0 else { return [:] }
        var out: [Int32: Double] = [:]
        for s in current {
            guard let before = previous[s.pid], s.energyNJ >= before else { continue }
            out[s.pid] = Double(s.energyNJ - before) / 1e9 / interval
        }
        return out
    }

    /// Outermost `.app` directory in a path (`/Applications/X.app/Contents/Frameworks/Y.app/...` → `/Applications/X.app`).
    public static func outermostApp(_ path: String) -> String? {
        let comps = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let i = comps.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return comps[...i].joined(separator: "/")
    }

    /// Groups per-process watts into apps (helpers summed into their app; the app's pid is its main executable's
    /// process, else the most energetic one), applies the threshold and the background filter, sorts descending.
    public static func apps(watts: [Int32: Double], identities: [Int32: ProcessIdentity], paths: [Int32: String],
                            minimum: Double, includeBackground: Bool) -> [EnergyApp] {
        struct Group { var identity: ProcessIdentity; var total = 0.0; var pid: Int32; var best = -1.0; var hasMain = false }
        var groups: [String: Group] = [:]
        for (pid, w) in watts {
            guard let id = identities[pid] else { continue }
            let key = id.appPath ?? "pid:\(pid)"
            var g = groups[key] ?? Group(identity: id, pid: pid)
            g.total += w
            let isMain = id.mainExecutablePath != nil && paths[pid] == id.mainExecutablePath
            if isMain && !g.hasMain { g.pid = pid; g.hasMain = true; g.identity = id }
            else if !g.hasMain && w > g.best { g.pid = pid }
            g.best = max(g.best, w)
            groups[key] = g
        }
        return groups.values
            .filter { $0.total >= minimum && (includeBackground || !$0.identity.isBackground) }
            .sorted { $0.total == $1.total ? $0.pid < $1.pid : $0.total > $1.total }
            .map { EnergyApp(pid: $0.pid, name: $0.identity.name, bundleID: $0.identity.bundleID,
                             energyImpact: ($0.total * 100).rounded() / 100, isBackground: $0.identity.isBackground) }
    }
}

/// libproc sampler. Unprivileged it sees the energy of the user's own processes only (others fail with EPERM
/// and are skipped); the daemon, as root, sees all.
public struct LibprocSampler: ProcessSampling {
    public init() {}

    public func sample() -> [ProcessSample] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return [] }
        return pids.prefix(Int(n)).compactMap { pid in
            guard pid > 0, let energy = Self.energy(pid) else { return nil }
            return ProcessSample(pid: pid, energyNJ: energy, path: Self.path(pid))
        }
    }

    /// Cumulative energy of a process in nanojoules.
    ///
    /// Uses `ri_energy_nj` (`RUSAGE_INFO_V6`). Verified on macOS 27.0.1 only; on a kernel that rejects V6 this
    /// returns nil for every process and the monitor lists nothing. Measured on the reference machine:
    /// `ri_billed_energy` (V4) stays at 0 for a process doing its own work (it counts energy billed to the
    /// process on behalf of others), while `ri_energy_nj` rose by ~1.7 J over a 2 s single-core busy loop.
    public static func energy(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v6()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        return r == 0 ? info.ri_energy_nj : nil
    }

    public static func path(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096) // PROC_PIDPATHINFO_MAXSIZE
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(decoding: buf.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Name and bundle from the outermost enclosing `.app` (bundle name, else folder name); otherwise the
    /// executable name. "Background" = not inside an `.app` bundle (daemons, agents, CLI tools): a heuristic,
    /// since apps can also run without UI.
    public func identity(forPath path: String?, pid: Int32) -> ProcessIdentity {
        guard let path else { return ProcessIdentity(name: "pid \(pid)", bundleID: nil, appPath: nil, mainExecutablePath: nil) }
        guard let app = EnergyMath.outermostApp(path) else {
            return ProcessIdentity(name: (path as NSString).lastPathComponent, bundleID: nil, appPath: nil, mainExecutablePath: nil)
        }
        let bundle = Bundle(url: URL(fileURLWithPath: app))
        let info = bundle?.infoDictionary ?? [:]
        let fallback = ((app as NSString).lastPathComponent as NSString).deletingPathExtension
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? fallback
        return ProcessIdentity(name: name, bundleID: bundle?.bundleIdentifier, appPath: app,
                               mainExecutablePath: bundle?.executableURL?.resolvingSymlinksInPath().path)
    }
}

/// Apps using significant energy (F20).
///
/// Energy impact = average power (W) of the process (`ri_energy_nj` delta / interval) since the
/// previous call. The first call has no previous sample: it takes a baseline, waits `initialWindow` seconds and
/// samples again (so `initialWindow` should be ≥ `minimumInterval`). Calls closer together than
/// `minimumInterval` return the previous result.
public actor ProcessEnergyMonitor: EnergyMonitoring {
    public nonisolated let thresholds: EnergyThresholds
    private let sampler: any ProcessSampling
    private let initialWindow: Double
    private let minimumInterval: Double
    private let clock: @Sendable () -> Date

    private var previous: [Int32: UInt64] = [:]
    private var previousDate: Date?
    private var lastWatts: [Int32: Double] = [:]
    private var lastPaths: [Int32: String] = [:]
    private var identityCache: [String: ProcessIdentity] = [:]

    public init(sampler: any ProcessSampling = LibprocSampler(), thresholds: EnergyThresholds = .default,
                initialWindow: Double = 1, minimumInterval: Double = 0.5, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.sampler = sampler; self.thresholds = thresholds; self.initialWindow = initialWindow
        self.minimumInterval = minimumInterval; self.clock = clock
    }

    public func apps(threshold: AppsThreshold, includeBackground: Bool) async -> [EnergyApp] {
        await refresh()
        var identities: [Int32: ProcessIdentity] = [:]
        for pid in lastWatts.keys { identities[pid] = identity(pid) }
        return EnergyMath.apps(watts: lastWatts, identities: identities, paths: lastPaths,
                               minimum: thresholds.minimum(for: threshold), includeBackground: includeBackground)
    }

    /// Per-process watts of the latest interval (refreshing first).
    public func processWatts() async -> [Int32: Double] {
        await refresh()
        return lastWatts
    }

    private func refresh() async {
        if previousDate == nil {
            take(sampler.sample(), at: clock(), compute: false)
            if initialWindow > 0 { try? await Task.sleep(nanoseconds: UInt64(initialWindow * 1e9)) }
        }
        let now = clock()
        // Too soon after the previous sample: keep the previous interval's result (and its baseline).
        if let last = previousDate, now.timeIntervalSince(last) < minimumInterval { return }
        take(sampler.sample(), at: now, compute: true)
    }

    private func take(_ samples: [ProcessSample], at date: Date, compute: Bool) {
        if compute, let last = previousDate {
            lastWatts = EnergyMath.watts(previous: previous, current: samples, interval: date.timeIntervalSince(last))
        }
        // Keep only live pids (prunes exited processes).
        previous = Dictionary(samples.map { ($0.pid, $0.energyNJ) }, uniquingKeysWith: { a, _ in a })
        lastPaths = Dictionary(samples.compactMap { s in s.path.map { (s.pid, $0) } }, uniquingKeysWith: { a, _ in a })
        previousDate = date
    }

    private func identity(_ pid: Int32) -> ProcessIdentity {
        let path = lastPaths[pid]
        if let path, let cached = identityCache[path] { return cached }
        let id = sampler.identity(forPath: path, pid: pid)
        if let path { identityCache[path] = id }
        return id
    }
}
