import SwiftUI
import VibeChargeCore

/// Opens windows and quits. The app wires real implementations; previews and snapshots use no-ops.
@MainActor
public final class WindowRouter: ObservableObject {
    public var openDashboard: () -> Void
    public var openSettings: () -> Void
    public var quit: () -> Void

    public init(openDashboard: @escaping () -> Void = {}, openSettings: @escaping () -> Void = {}, quit: @escaping () -> Void = {}) {
        self.openDashboard = openDashboard; self.openSettings = openSettings; self.quit = quit
    }
}

/// The menu bar popover (PID F23).
public struct PopoverView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: UISettings
    @ObservedObject var router: WindowRouter
    /// False for offscreen snapshots (NSScrollView does not render there).
    var scrollable: Bool
    @State private var editing: Bool

    public init(model: AppModel, router: WindowRouter, scrollable: Bool = true, editing: Bool = false) {
        self.model = model
        self.settings = model.settings
        self.router = router
        self.scrollable = scrollable
        self._editing = State(initialValue: editing)
    }

    public static let width: CGFloat = 340

    public var body: some View {
        VStack(spacing: 0) {
            header.padding(12)
            Divider()
            Group {
                if scrollable {
                    ScrollView { content.padding(12) }.frame(maxHeight: 620)
                } else {
                    content.padding(12)
                }
            }
            Divider()
            footer.padding(.horizontal, 8).padding(.vertical, 6)
        }
        .frame(width: Self.width)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: model.status.map { MenuBarLabelModel.statusSymbol(for: $0.state) } ?? MenuBarLabelModel.unreachableSymbol)
                .font(.title2)
                .foregroundStyle(model.status?.state.color ?? .red)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("VibeCharge").font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if settings.popoverShowPercentage, let s = model.status {
                VStack(alignment: .trailing, spacing: 0) {
                    Text("\(s.battery.percent)%").font(.title2.weight(.semibold)).monospacedDigit()
                    Text("HW \(Fmt.percent(s.battery.hardwarePercent))").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var subtitle: String {
        guard let s = model.status else { return model.connection.isConnected ? "Loading…" : "Daemon unreachable" }
        var parts = [s.state.title, "limit \(s.limit)%"]
        if !s.enforced { parts.append("read-only") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 10) {
            ModelBanners(model: model)
            if editing {
                PopoverEditor(settings: settings) { editing = false }
            } else {
                let widgets = model.popoverWidgets
                if widgets.isEmpty {
                    Text("No widgets. Click the pencil to add some.").font(.caption).foregroundStyle(.secondary).padding()
                }
                ForEach(widgets) { widget in PopoverWidgetView(model: model, widget: widget) }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 2) {
            Button { editing.toggle() } label: { Image(systemName: editing ? "checkmark" : "pencil") }
                .buttonStyle(IconButtonStyle()).help(editing ? "Done" : "Edit widgets")
            Spacer()
            if let updated = model.lastUpdated {
                Text(updated, style: .time).font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            Button { router.openDashboard() } label: { Image(systemName: "rectangle.grid.1x2") }
                .buttonStyle(IconButtonStyle()).help("Dashboard")
            Button { router.openSettings() } label: { Image(systemName: "gearshape") }
                .buttonStyle(IconButtonStyle()).help("Settings")
            Button { router.quit() } label: { Image(systemName: "power") }
                .buttonStyle(IconButtonStyle()).help("Quit VibeCharge")
        }
    }
}

/// Renders one layout entry.
struct PopoverWidgetView: View {
    @ObservedObject var model: AppModel
    let widget: PopoverWidget

    var body: some View {
        switch widget.kind {
        case .status: StatusWidget(model: model)
        case .specifications: SpecificationsWidget(model: model, widget: widget)
        case .powerFlow: PowerFlowWidget(model: model)
        case .highUsageApps: HighUsageAppsWidget(model: model)
        case .powerMode: PowerModeWidget(model: model, widget: widget)
        case .sleepControl: SleepControlWidget(model: model)
        case .calibration: CalibrationWidget(model: model)
        case .batteryLevelGraph, .temperatureGraph, .powerConsumptionGraph, .maxCapacityGraph, .cycleCountGraph:
            HistoryGraphWidget(model: model, kind: widget.kind)
        }
    }
}

/// Edit mode (PID F23): presets, add/remove/reorder, per-widget options, Done.
struct PopoverEditor: View {
    @ObservedObject var settings: UISettings
    var onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Presets").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(PopoverPreset.allCases) { p in
                    Button(p.title) { settings.applyPreset(p) }
                        .buttonStyle(.pill(.accentColor, prominent: PopoverPreset.matching(settings.popoverLayout) == p))
                }
            }

            Text("Shown").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            VStack(spacing: 4) {
                ForEach(Array(settings.popoverLayout.enumerated()), id: \.element.id) { index, widget in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: widget.kind.symbol).frame(width: 16).foregroundStyle(.secondary)
                            Text(widget.kind.title).font(.caption)
                            Spacer()
                            Button { settings.moveWidget(widget.kind, by: -1) } label: { Image(systemName: "chevron.up") }
                                .buttonStyle(IconButtonStyle()).disabled(index == 0)
                            Button { settings.moveWidget(widget.kind, by: 1) } label: { Image(systemName: "chevron.down") }
                                .buttonStyle(IconButtonStyle()).disabled(index == settings.popoverLayout.count - 1)
                            Button { settings.removeWidget(widget.kind) } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                                .buttonStyle(IconButtonStyle())
                        }
                        options(for: widget)
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                }
            }

            let missing = PopoverWidgetKind.placeable.filter { k in !settings.popoverLayout.contains { $0.kind == k } }
            if !missing.isEmpty {
                Text("Add").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                FlowLayout(spacing: 5) {
                    ForEach(missing) { kind in
                        Button { settings.addWidget(kind) } label: { Label(kind.title, systemImage: "plus") }.buttonStyle(.pill(.green))
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done", action: onDone).buttonStyle(.pill(.accentColor, prominent: true))
            }
        }
    }

    @ViewBuilder
    private func options(for widget: PopoverWidget) -> some View {
        switch widget.kind {
        case .powerMode:
            HStack(spacing: 5) {
                ForEach(PowerModeWidgetStyle.allCases) { style in
                    Button(style.title) { settings.updateWidget(.powerMode(style)) }
                        .buttonStyle(.pill(.secondary, prominent: widget.powerModeStyle == style))
                }
            }
            .padding(.leading, 22)
        case .specifications:
            FlowLayout(spacing: 4) {
                ForEach(SpecificationRow.allCases) { row in
                    let on = widget.specificationRows.contains(row)
                    Button(row.title) {
                        var rows = widget.specificationRows
                        if on { rows.removeAll { $0 == row } } else { rows = SpecificationRow.allCases.filter { rows.contains($0) || $0 == row } }
                        if !rows.isEmpty { settings.updateWidget(.specifications(rows)) }
                    }
                    .buttonStyle(.pill(.secondary, prominent: on))
                }
            }
            .padding(.leading, 22)
        default:
            EmptyView()
        }
    }
}

/// Minimal wrapping layout for chips (macOS 13 `Layout`).
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.indices {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].indices.isEmpty && rows[rows.count - 1].width + spacing + size.width > width {
                rows.append(Row())
            }
            var r = rows[rows.count - 1]
            r.width += (r.indices.isEmpty ? 0 : spacing) + size.width
            r.height = max(r.height, size.height)
            r.indices.append(i)
            rows[rows.count - 1] = r
        }
        return rows
    }
}
