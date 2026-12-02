import Foundation
import VibeChargeCore

/// Human-readable `vcharge status` (PID §6.3).
public enum StatusRenderer {
    public static func render(_ s: StatusSnapshot, color: Bool = false) -> String {
        func bold(_ t: String) -> String { color ? "\u{1B}[1m\(t)\u{1B}[0m" : t }
        func fmt(_ v: Double?, _ digits: Int = 1, _ unit: String) -> String? {
            v.map { String(format: "%.\(digits)f", $0) + unit }
        }
        func row(_ label: String, _ value: String) -> String { label.padding(toLength: 15, withPad: " ", startingAt: 0) + value }

        var lines: [String] = []

        var stateDetail = "limit \(s.limit)%"
        if s.sailing.enabled { stateDetail += ", sailing range \(s.sailing.lower)–\(s.limit)%" }
        if s.targetLimit != s.limit { stateDetail += ", target \(s.targetLimit)%" }
        if let phase = s.calibrationPhase { stateDetail += ", calibration: \(phase.rawValue)" }
        if s.enforced {
            lines.append(row("State", "\(bold(s.state.rawValue))  (\(stateDetail))"))
        } else {
            lines.append(row("State", "\(bold(s.state.rawValue))  (observed; VibeCharge is NOT controlling charging: read-only)"))
            lines.append(row("Configured", stateDetail))
        }
        if let hl = s.hardwareLimit { lines.append(row("Mac limit", "\(hl)% (in force now)")) }

        var battery = ["\(s.battery.percent)%" + (s.battery.hardwarePercent.map { " (hardware \($0)%)" } ?? "")]
        battery.append(s.battery.charging ? "charging" : "not charging")
        if let t = fmt(s.battery.temperatureC, 1, " °C") { battery.append(t) }
        if let m = s.battery.timeRemainingMin { battery.append("\(m / 60)h \(m % 60)m " + (s.adapter.connected ? "to full" : "remaining")) }
        lines.append(row("Battery", battery.joined(separator: " · ")))

        if s.adapter.connected {
            var adapter = ["connected"]
            if let w = s.adapter.watts { adapter.append("\(w) W") }
            if let n = s.adapter.name { adapter.append(n) }
            if let d = fmt(s.adapter.drawW, 1, " W") { adapter.append("drawing \(d)") }
            if !s.adapter.enabled { adapter.append("DISABLED (discharging)") }
            lines.append(row("Adapter", adapter.joined(separator: " · ")))
        } else {
            lines.append(row("Adapter", "not connected"))
        }

        var health: [String] = []
        if let m = s.health.maxCapacityPct { health.append("\(m)% max capacity") }
        if let c = s.health.cycles { health.append("\(c) cycles") }
        if !health.isEmpty { lines.append(row("Health", health.joined(separator: " · "))) }

        var features = ["heat-protection: " + (s.heatProtection.enabled ? "on (\(s.heatProtection.maxTempC) °C\(s.heatProtection.tripped ? ", TRIPPED" : ""))" : "off")]
        features.append("sailing: " + (s.sailing.enabled ? "on (\(s.sailing.interval)%)" : "off"))
        if s.sleep.prevented {
            features.append("sleep: prevented" + (s.sleep.indefinitely ? " indefinitely" : ""))
        }
        lines.append(row("Features", features.joined(separator: " · ")))

        lines.append(row("macOS calib.", s.macosCalibration.active ? "ACTIVE (macOS is forcing a full charge)" : "not active"))

        let up = s.daemon.uptimeSec
        let uptime = up >= 86400 ? "\(up / 86400)d \((up % 86400) / 3600)h" : up >= 3600 ? "\(up / 3600)h \((up % 3600) / 60)m" : "\(up / 60)m"
        let caps = s.enforced ? s.daemon.capabilities.joined(separator: ", ")
            : (["charging read-only"] + s.daemon.capabilities).joined(separator: ", ")
        lines.append(row("Daemon", "running · v\(s.daemon.version) · backend \(s.daemon.backend) (\(caps)) · uptime \(uptime)"))

        for w in s.warnings { lines.append(row("Warning", w)) }
        return lines.joined(separator: "\n")
    }
}
