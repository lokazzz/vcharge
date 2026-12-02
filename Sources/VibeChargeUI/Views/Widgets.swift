import Charts
import SwiftUI
import VibeChargeCore

// Popover widgets (PID F23).

// MARK: - Status (state, limit slider, Discharge / Top Up / Calibrate)

struct StatusWidget: View {
    @ObservedObject var model: AppModel
    @State private var draftLimit: Int?

    var body: some View {
        WidgetCard("Status", symbol: "battery.75") {
            if let s = model.status {
                Text(s.state.title)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .foregroundStyle(s.state.color)
                    .background(Capsule().fill(s.state.color.opacity(0.15)))
            }
        } content: {
            if let s = model.status {
                content(s)
            } else {
                Text("Waiting for the daemon…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func content(_ s: StatusSnapshot) -> some View {
        let limit = draftLimit ?? s.limit
        let locked = s.macosCalibration.active
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Charge limit").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(limit)%").font(.callout.weight(.semibold)).monospacedDigit()
            }
            LimitSlider(limit: Binding(get: { draftLimit ?? s.limit }, set: { draftLimit = $0 }),
                        range: LimitSteps.range(for: s), batteryPercent: s.battery.percent,
                        sailingLower: s.sailingLowerBound, step: LimitSteps.step(for: s),
                        enabled: !locked && model.connection.isConnected) { value in
                Task {
                    await model.setLimit(value)
                    draftLimit = nil
                }
            }
            HStack(spacing: 4) {
                if let lower = s.sailingLowerBound {
                    Image(systemName: "wind").foregroundStyle(.teal)
                    Text("Sailing \(lower)–\(s.limit)%")
                } else {
                    Text("Battery \(s.battery.percent)%")
                }
                if let hl = s.hardwareLimit, hl != s.limit {
                    Text("· Mac limit \(hl)%").foregroundStyle(.orange)
                }
            }
            .font(.caption2).foregroundStyle(.secondary)

            HStack(spacing: 6) {
                if s.state == .discharging {
                    Button("Stop Discharge") { Task { await model.stopDischarge() } }.buttonStyle(.pill(.orange, prominent: true))
                } else if model.configBool("auto-discharge") != true {
                    // PID F03: with Automatic Discharge on, the manual button is hidden.
                    Button("Discharge") { Task { await model.discharge() } }
                        .buttonStyle(.pill(.orange)).disabled(s.battery.percent <= s.limit || !s.adapter.connected)
                }
                if s.state == .topup {
                    Button("Stop Top Up") { Task { await model.topUp(start: false) } }.buttonStyle(.pill(.green, prominent: true))
                } else {
                    Button("Top Up") { Task { await model.topUp(start: true) } }.buttonStyle(.pill(.green))
                }
                if s.calibrationPhase != nil {
                    Button("Stop Calibration") { Task { await model.calibrate(start: false) } }
                        .buttonStyle(.pill(.purple, prominent: true)).disabled(locked)
                } else {
                    Button("Calibrate") { Task { await model.calibrate(start: true) } }.buttonStyle(.pill(.purple))
                }
            }
            .disabled(locked || !model.connection.isConnected || model.busy)
        }
    }
}

// MARK: - Specifications

struct SpecificationsWidget: View {
    @ObservedObject var model: AppModel
    let widget: PopoverWidget

    var body: some View {
        WidgetCard("Specifications", symbol: PopoverWidgetKind.specifications.symbol) {
            if let s = model.status {
                VStack(spacing: 3) {
                    ForEach(widget.specificationRows) { row in KeyValueRow(key: row.title, value: row.value(s)) }
                }
            } else {
                Text(Fmt.missing).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Power Flow (F21)

struct PowerFlowWidget: View {
    @ObservedObject var model: AppModel

    var body: some View {
        WidgetCard("Power Flow", symbol: PopoverWidgetKind.powerFlow.symbol) {
            if let s = model.status, let g = PowerFlowGeometry.make(status: s) {
                PowerFlowDiagram(geometry: g, batteryPercent: s.battery.percent)
            } else if model.status != nil {
                UnavailableView(message: "This Mac does not report power-flow telemetry.")
            }
        }
    }
}

struct PowerFlowDiagram: View {
    let geometry: PowerFlowGeometry
    let batteryPercent: Int

    private func point(_ n: PowerFlowGeometry.Node, in size: CGSize) -> CGPoint {
        switch n {
        case .charger: CGPoint(x: 26, y: size.height / 2 - 14)
        case .battery: CGPoint(x: size.width / 2, y: size.height - 26)
        case .mac: CGPoint(x: size.width - 26, y: size.height / 2 - 14)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    Canvas { ctx, size in
                        for stream in geometry.streams {
                            let a = point(stream.from, in: size), b = point(stream.to, in: size)
                            var path = Path()
                            path.move(to: a)
                            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 - (stream.from == .charger && stream.to == .mac ? 18 : 0))
                            path.addQuadCurve(to: b, control: mid)
                            let color: Color = stream.from == .battery ? .orange : .green
                            ctx.stroke(path, with: .color(color.opacity(0.75)), style: StrokeStyle(lineWidth: max(1.5, stream.width), lineCap: .round))
                        }
                    }
                    node(.charger, symbol: "powerplug.fill", label: Fmt.watts(geometry.adapterW), size: size)
                    node(.battery, symbol: MenuBarLabelModel.batterySymbol(percent: batteryPercent, charging: geometry.state == .charging),
                         label: geometry.batteryW >= 0 ? "+\(Fmt.watts(geometry.batteryW))" : Fmt.watts(geometry.batteryW), size: size)
                    node(.mac, symbol: "laptopcomputer", label: Fmt.watts(geometry.systemW), size: size)
                }
            }
            .frame(height: 104)
            Text(geometry.state.title).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func node(_ n: PowerFlowGeometry.Node, symbol: String, label: String, size: CGSize) -> some View {
        VStack(spacing: 1) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .frame(width: 30, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.15)))
            Text(label).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
        }
        .position(x: point(n, in: size).x, y: point(n, in: size).y + 8)
    }
}

// MARK: - High Usage Apps (F20)

struct HighUsageAppsWidget: View {
    @ObservedObject var model: AppModel
    var limit = 5

    var body: some View {
        WidgetCard("High Usage Apps", symbol: PopoverWidgetKind.highUsageApps.symbol) {
            switch model.availability(of: .apps) {
            case .unavailable(let message): UnavailableView(message: message)
            default:
                if model.apps.isEmpty {
                    Text("No apps using significant energy").font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 4) {
                        ForEach(model.apps.prefix(limit), id: \.pid) { app in
                            HStack(spacing: 6) {
                                Image(systemName: app.isBackground ? "gearshape" : "app.fill").foregroundStyle(.secondary).frame(width: 14)
                                Text(app.name).font(.caption).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(String(format: "%.0f", app.energyImpact)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                if model.terminator.canQuit(pid: app.pid) {
                                    Button("Quit") { model.quit(app) }.buttonStyle(.pill(.red))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Power Mode (F19)

struct PowerModeWidget: View {
    @ObservedObject var model: AppModel
    let widget: PopoverWidget

    var body: some View {
        WidgetCard("Power Mode", symbol: PopoverWidgetKind.powerMode.symbol) {
            Text(model.lowPowerMode ? "Low Power" : "Normal")
                .font(.caption2.weight(.semibold)).foregroundStyle(model.lowPowerMode ? .yellow : .secondary)
        } content: {
            if widget.powerModeStyle == .compact {
                HStack {
                    Text("Low Power Mode").font(.caption)
                    Spacer()
                    lpmButton
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Low Power Mode").font(.caption)
                        Spacer()
                        lpmButton
                    }
                    if let policy = model.configValue("power-mode.lpm") {
                        KeyValueRow(key: "Policy", value: LowPowerModePolicy(rawValue: policy.text)?.title ?? policy.text)
                    }
                    switch model.availability(of: .powerMode) {
                    case .unavailable(let message): UnavailableView(message: message)
                    default:
                        if let pm = model.powerMode, pm.supportsHighPower {
                            KeyValueRow(key: "Energy mode (battery)", value: pm.energyModeBattery?.title ?? Fmt.missing)
                            KeyValueRow(key: "Energy mode (adapter)", value: pm.energyModeAdapter?.title ?? Fmt.missing)
                        }
                    }
                }
            }
        }
    }

    private var lpmButton: some View {
        Button(model.lowPowerMode ? "Turn Off" : "Turn On") { Task { await model.toggleLowPowerMode() } }
            .buttonStyle(.pill(.yellow, prominent: model.lowPowerMode))
            .disabled(!model.connection.isConnected)
    }
}

extension LowPowerModePolicy {
    var title: String {
        switch self {
        case .alwaysOff: "Always Off"
        case .alwaysOn: "Always On"
        case .batteryOnly: "Only on Battery"
        case .adapterOnly: "Only on Adapter"
        }
    }
}

extension EnergyMode {
    var title: String {
        switch self {
        case .auto: "Automatic"
        case .low: "Low Power"
        case .high: "High Power"
        }
    }
}

// MARK: - Sleep Control (F14)

struct SleepControlWidget: View {
    @ObservedObject var model: AppModel
    @State private var customMinutes = 90
    @State private var showCustom = false

    var body: some View {
        WidgetCard("Sleep Control", symbol: PopoverWidgetKind.sleepControl.symbol) {
            if let s = model.status, s.sleep.prevented { Image(systemName: "cup.and.saucer.fill").foregroundStyle(.orange) }
        } content: {
            if let s = model.status, s.sleep.indefinitely || s.sleep.preventedUntil != nil {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Sleep is disabled").font(.caption.weight(.semibold))
                        Text(remaining(s)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Stop") { Task { await model.allowSleep() } }.buttonStyle(.pill(.red, prominent: true))
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        ForEach(Self.presets, id: \.label) { p in
                            Button(p.label) { Task { await model.preventSleep(seconds: p.seconds) } }.buttonStyle(.pill)
                        }
                        Button("Custom") { showCustom.toggle() }.buttonStyle(.pill(.secondary))
                    }
                    if showCustom {
                        HStack(spacing: 6) {
                            Button { customMinutes = max(5, customMinutes - 15) } label: { Image(systemName: "minus") }.buttonStyle(.pill(.secondary))
                            Text(Fmt.countdown(seconds: customMinutes * 60)).font(.caption.monospacedDigit()).frame(minWidth: 54)
                            Button { customMinutes = min(24 * 60, customMinutes + 15) } label: { Image(systemName: "plus") }.buttonStyle(.pill(.secondary))
                            Spacer()
                            Button("Start") { Task { await model.preventSleep(seconds: customMinutes * 60); showCustom = false } }
                                .buttonStyle(.pill(.accentColor, prominent: true))
                        }
                    }
                }
                .disabled(!model.connection.isConnected)
            }
        }
    }

    static let presets: [(label: String, seconds: Int?)] = [("30m", 1800), ("1h", 3600), ("3h", 10_800), ("∞", nil)]

    private func remaining(_ s: StatusSnapshot) -> String {
        if s.sleep.indefinitely { return "Until you stop it" }
        guard let until = s.sleep.preventedUntil else { return "" }
        return "\(Fmt.countdown(seconds: Int(until.timeIntervalSince(model.lastUpdated ?? Date())))) remaining"
    }
}

// MARK: - Calibration (shown automatically while calibrating, F06/F07)

struct CalibrationWidget: View {
    @ObservedObject var model: AppModel

    var body: some View {
        WidgetCard("Calibration", symbol: "gauge") {
            if let s = model.status {
                if s.macosCalibration.active {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("macOS is forcing a battery calibration").font(.caption.weight(.semibold))
                        Text("Charging to 100%. The limit and Stop Calibration are locked until the battery is full and no longer charging.")
                            .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } else if let phase = s.calibrationPhase {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            ForEach(1...3, id: \.self) { i in
                                Capsule().fill(i <= phase.step ? Color.purple : Color.primary.opacity(0.12)).frame(height: 5)
                            }
                        }
                        HStack {
                            Text("Step \(phase.step) of 3: \(phase.title)").font(.caption)
                            Spacer()
                            Button("Stop") { Task { await model.calibrate(start: false) } }.buttonStyle(.pill(.purple))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Graphs (Swift Charts)

struct HistoryGraphWidget: View {
    @ObservedObject var model: AppModel
    let kind: PopoverWidgetKind

    var body: some View {
        WidgetCard(kind.title, symbol: kind.symbol) {
            if let last = series?.points.last { Text(format(last.value)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
        } content: {
            switch model.availability(of: .history) {
            case .unavailable(let message): UnavailableView(message: message)
            default:
                if let points = series?.points, points.count > 1 {
                    HistoryChart(points: points, color: color, unit: unit)
                } else {
                    Text("Collecting data…").font(.caption).foregroundStyle(.secondary).frame(height: 60)
                }
            }
        }
    }

    private var series: HistorySeries? { kind.metric.flatMap { model.history[$0] } }

    private var color: Color {
        switch kind {
        case .batteryLevelGraph: .green
        case .temperatureGraph: .red
        case .powerConsumptionGraph: .orange
        case .maxCapacityGraph: .pink
        default: .blue
        }
    }

    private var unit: String {
        switch kind {
        case .batteryLevelGraph, .maxCapacityGraph: "%"
        case .temperatureGraph: "°C"
        case .powerConsumptionGraph: "W"
        default: ""
        }
    }

    private func format(_ v: Double) -> String {
        switch kind {
        case .temperatureGraph: Fmt.temperature(v)
        case .powerConsumptionGraph: Fmt.watts(v)
        case .cycleCountGraph: String(Int(v.rounded()))
        default: "\(Int(v.rounded()))%"
        }
    }
}

struct HistoryChart: View {
    let points: [HistoryPoint]
    let color: Color
    let unit: String

    var body: some View {
        let values = points.map(\.value)
        let lo = values.min() ?? 0, hi = values.max() ?? 1
        let pad = max((hi - lo) * 0.15, 0.5)
        Chart(points, id: \.date) { p in
            AreaMark(x: .value("Time", p.date), yStart: .value("Base", lo - pad), yEnd: .value(unit, p.value))
                .foregroundStyle(color.opacity(0.15))
            LineMark(x: .value("Time", p.date), y: .value(unit, p.value))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartYScale(domain: (lo - pad)...(hi + pad))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour())
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .frame(height: 70)
    }
}
