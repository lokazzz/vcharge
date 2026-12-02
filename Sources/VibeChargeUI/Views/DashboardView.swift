import SwiftUI
import VibeChargeCore

/// Dashboard window: power bar with expandable Power Flow, battery health, and apps.
public struct DashboardView: View {
    @ObservedObject var model: AppModel
    var scrollable: Bool
    @State private var flowExpanded: Bool

    public init(model: AppModel, scrollable: Bool = true, flowExpanded: Bool = false) {
        self.model = model
        self.scrollable = scrollable
        self._flowExpanded = State(initialValue: flowExpanded)
    }

    public var body: some View {
        Group {
            if scrollable { ScrollView { content } } else { content }
        }
        .frame(minWidth: 520, minHeight: 480)
        .onAppear { model.dashboardVisible = true; Task { await model.refresh(force: true) } }
        .onDisappear { model.dashboardVisible = false }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            ModelBanners(model: model)
            if let s = model.status {
                powerSection(s)
                HStack(alignment: .top, spacing: 14) {
                    healthSection(s)
                    appsSection
                }
                HStack(alignment: .top, spacing: 14) {
                    HistoryGraphWidget(model: model, kind: .batteryLevelGraph)
                    HistoryGraphWidget(model: model, kind: .powerConsumptionGraph)
                }
                daemonSection(s)
            } else {
                Text(model.connection.isConnected ? "Loading…" : "No data: the daemon is not reachable.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .padding(18)
    }

    private func powerSection(_ s: StatusSnapshot) -> some View {
        WidgetCard("Power", symbol: "bolt.fill") {
            Text(s.state.title).font(.caption.weight(.semibold)).foregroundStyle(s.state.color)
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                PowerBar(percent: s.battery.percent, limit: s.limit, sailingLower: s.sailingLowerBound, tint: s.state.color)
                HStack(spacing: 14) {
                    stat("Limit", "\(s.limit)%")
                    stat("Hardware", Fmt.percent(s.battery.hardwarePercent))
                    stat("Adapter", s.adapter.connected ? (s.adapter.watts.map { "\($0) W" } ?? "Connected") : "Unplugged")
                    stat("Drawing", Fmt.watts(s.adapter.drawW))
                    stat(s.adapter.connected ? "To full" : "Remaining", Fmt.duration(minutes: s.battery.timeRemainingMin))
                }
                Button {
                    flowExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right").rotationEffect(.degrees(flowExpanded ? 90 : 0))
                        Text("Power Flow")
                    }
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                if flowExpanded {
                    if let g = PowerFlowGeometry.make(status: s, maxWidth: 18) {
                        PowerFlowDiagram(geometry: g, batteryPercent: s.battery.percent).frame(maxWidth: 420)
                    } else {
                        UnavailableView(message: "This Mac does not report power-flow telemetry.")
                    }
                }
            }
        }
    }

    private func healthSection(_ s: StatusSnapshot) -> some View {
        WidgetCard("Health", symbol: "heart.fill") {
            VStack(spacing: 4) {
                KeyValueRow(key: "Max capacity", value: Fmt.percent(s.health.maxCapacityPct))
                KeyValueRow(key: "Cycles", value: s.health.cycles.map(String.init) ?? Fmt.missing)
                KeyValueRow(key: "Condition", value: Fmt.missing)
                KeyValueRow(key: "Full charge capacity", value: Fmt.milliampHours(s.fullChargeCapacitymAh))
                KeyValueRow(key: "Design capacity", value: Fmt.milliampHours(s.designCapacitymAh))
                KeyValueRow(key: "Temperature", value: Fmt.temperature(s.battery.temperatureC))
                KeyValueRow(key: "Voltage", value: Fmt.volts(s.battery.voltageV))
            }
        }
    }

    private var appsSection: some View {
        HighUsageAppsWidget(model: model, limit: 8)
    }

    private func daemonSection(_ s: StatusSnapshot) -> some View {
        WidgetCard("Daemon", symbol: "server.rack") {
            VStack(spacing: 4) {
                KeyValueRow(key: "Version", value: s.daemon.version)
                KeyValueRow(key: "Backend", value: s.daemon.backend + (s.enforced ? "" : " (read-only)"))
                KeyValueRow(key: "Uptime", value: Fmt.uptime(seconds: s.daemon.uptimeSec))
                KeyValueRow(key: "Capabilities", value: s.daemon.capabilities.isEmpty ? "none" : s.daemon.capabilities.joined(separator: ", "))
                ForEach(s.warnings, id: \.self) { w in
                    Label(w, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
                }
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium)).monospacedDigit()
        }
    }
}
