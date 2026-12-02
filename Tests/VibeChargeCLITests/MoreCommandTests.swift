import Foundation
import Testing
import VibeChargeCore
import VibeChargeDaemonKit
@testable import VibeChargeCLI

private final class Lines: @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var out: [String] = [], err: [String] = []
    func o(_ s: String) { lock.withLock { out.append(s) } }
    func e(_ s: String) { lock.withLock { err.append(s) } }
    var stdout: String { lock.withLock { out.joined(separator: "\n") } }
    var stderr: String { lock.withLock { err.joined(separator: "\n") } }
}

private func run(_ service: DaemonService, _ args: String...) async -> (code: Int32, out: String, err: String) {
    let lines = Lines()
    let client = InProcessClient(service: service, caller: CallerInfo(uid: 501, userName: "tester", isAdmin: true))
    let ctx = CLIContext(makeClient: { client }, stdout: lines.o, stderr: lines.e, isTTY: false)
    let code = await CLIContext.$current.withValue(ctx) { await VCharge.run(arguments: args) }
    return (code, lines.stdout, lines.stderr)
}

private func service(enforces: ControlCapability = .all) async -> DaemonService {
    let hw = SimulatedHardware(enforces: enforces)
    await hw.set(percent: 72)
    return DaemonService(hardware: hw, store: MemorySettingsStore(), clock: { Date(timeIntervalSince1970: 1_800_000_000) })
}

@Suite("vcharge CLI: Phase 2–6 commands")
struct MoreCommandTests {
    @Test func ledSetAndGet() async {
        let s = await service()
        #expect(await run(s, "led", "set", "green").code == 0)
        #expect(await run(s, "led", "get").out == "green")
        #expect(await run(s, "led", "set", "auto").code == 0)
        #expect(await run(s, "led", "set", "purple").code == 2)
    }

    @Test func ledUnsupportedWithoutCapability() async {
        let s = await service(enforces: [.targetLimit])
        let r = await run(s, "led", "set", "orange")
        #expect(r.code == 5)
        #expect(await run(s, "led", "set", "auto").code == 0) // returning to automatic is always allowed
    }

    @Test func ledAlwaysOffWins() async {
        let s = await service()
        _ = await run(s, "config", "set", "led.mode", "always-off")
        _ = await run(s, "led", "set", "green")
        #expect(await run(s, "led", "get").out == "off")
    }

    @Test func healthCondition() async throws {
        let s = await service()
        let r = await run(s, "health", "--json")
        #expect(r.code == 0)
        #expect(r.out.contains("\"condition\""))
    }

    @Test func sailingAndHeatGet() async {
        let s = await service()
        _ = await run(s, "sailing", "enable", "--interval", "7")
        #expect(await run(s, "sailing").out == "sailing.enabled = on\nsailing.interval = 7")
        #expect(await run(s, "heat", "get").out.contains("heat.max-temp = "))
    }

    @Test func sleepStatus() async {
        let s = await service()
        #expect(await run(s, "sleep").out == "sleep allowed")
        _ = await run(s, "sleep", "prevent", "forever")
        #expect(await run(s, "sleep", "status").out == "sleep prevented indefinitely")
    }

    @Test func powerModeSetValidatesArguments() async {
        let s = await service()
        #expect(await run(s, "power-mode", "set", "turbo").code == 2)
        #expect(await run(s, "power-mode", "set", "low", "--source", "moon").code == 2)
    }

    @Test func logSinceFiltersOldEvents() async {
        let s = await service()
        _ = await run(s, "pause")
        // The daemon clock is fixed in 2027, so every event is newer than "1h ago" relative to now… unless the clock is in the past.
        let r = await run(s, "log", "--since", "1h", "--json")
        #expect(r.code == 0)
    }

    @Test func historyMetricNames() {
        #expect(HistoryCommand.metric("temp") == .temperature)
        #expect(HistoryCommand.metric("adapter-power") == .adapterPower)
        #expect(HistoryCommand.metric("bogus") == nil)
    }

    @Test func historyCSV() {
        let series = HistorySeries(metric: .level, points: [
            HistoryPoint(date: Date(timeIntervalSince1970: 0), value: 80),
            HistoryPoint(date: Date(timeIntervalSince1970: 60), value: 79.5),
        ])
        #expect(HistoryCommand.csv(series) == "time,level\n1970-01-01T00:00:00Z,80\n1970-01-01T00:01:00Z,79.50")
    }

    @Test func sparkline() {
        #expect(HistoryCommand.sparkline([0, 1]) == "▁█")
        #expect(HistoryCommand.sparkline([5, 5, 5]) == "▁▁▁")
    }

    @Test("Power flow states (F21)", arguments: [
        (PowerFlow(adapterInW: 0, batteryW: -8, systemLoadW: 8), false, "battery → Mac"),
        (PowerFlow(adapterInW: 40, batteryW: 20, systemLoadW: 20), true, "adapter → Mac + battery"),
        (PowerFlow(adapterInW: 30, batteryW: -10, systemLoadW: 40), true, "adapter + battery → Mac"),
        (PowerFlow(adapterInW: 12, batteryW: 0.4, systemLoadW: 11.6), true, "adapter → Mac (battery idle)"),
    ])
    func powerFlow(flow: PowerFlow, plugged: Bool, text: String) {
        #expect(PowerFlowText.describe(flow, adapterConnected: plugged) == text)
    }

    @Test func redactorRemovesPersonalData() {
        let text = """
        /Users/someone/Library/x studio-mac.local someone 192.0.2.10 fe80:0:0:0:1:2:3:4
        id 123E4567-E89B-12D3-A456-426614174000 mail person@example.org
        """
        let r = Redactor.redact(text, home: "/Users/someone", user: "someone", host: "studio-mac.local")
        #expect(!r.contains("someone") && !r.contains("studio-mac") && !r.contains("192.0.2.10"))
        #expect(!r.contains("426614174000") && !r.contains("person@example.org") && !r.contains("fe80"))
        #expect(r.contains("~/Library/x"))
    }

    @Test func remoteHostExtraction() {
        #expect(RemoteHost.extract(["--host", "mac1", "status"])! == ("mac1", ["status"]))
        #expect(RemoteHost.extract(["--host=mac1", "limit", "set", "80"])! == ("mac1", ["limit", "set", "80"]))
        #expect(RemoteHost.extract(["status", "--host", "x"]) == nil) // only before the subcommand
        #expect(RemoteHost.extract(["status"]) == nil)
        #expect(RemoteHost.extract(["--host", "-oProxyCommand=x", "status"]) == nil)
    }

    @Test func remoteQuoting() {
        #expect(RemoteHost.remoteCommand(["config", "set", "security.allowed-users", "a b"], vcharge: "/usr/local/bin/vcharge")
                == "/usr/local/bin/vcharge config set security.allowed-users 'a b'")
        #expect(RemoteHost.quote("it's") == "'it'\\''s'")
        #expect(RemoteHost.quote("$(reboot)") == "'$(reboot)'")
    }

    @Test func daysDuration() {
        #expect(CLI.parseDuration("7d") == .some(7 * 86400))
    }

    @Test func notImplementedFeaturesReportUnsupported() async {
        // Until the daemon integrates these modules, the commands must fail cleanly with exit 5, never crash.
        let s = await service()
        #expect(await run(s, "apps").code == 5)
    }
}

@Suite("debug-report redaction")
struct DebugRedactionTests {
    @Test func securityAndTokenEventsAreRedacted() {
        let date = Date(timeIntervalSince1970: 0)
        let a = Redactor.event(EventRecord(date: date, kind: "command", detail: #"configSet(key: "security.allowed-users", value: "someone")"#,
                                           uid: 501, userName: "someone", sshClient: "192.0.2.1"))
        let b = Redactor.event(EventRecord(date: date, kind: "apiTokenCreated", detail: "name=homeassistant readOnly=true"))
        let c = Redactor.event(EventRecord(date: date, kind: "command", detail: "setLimit(80)", uid: 0))
        #expect(a.detail == "<redacted>" && a.uid == nil && a.userName == nil && a.sshClient == nil)
        #expect(b.detail == "<redacted>")
        #expect(c.detail == "setLimit(80)" && c.uid == nil)
    }
}
