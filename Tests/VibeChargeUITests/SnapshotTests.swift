import AppKit
import Foundation
import SwiftUI
import Testing
import VibeChargeCore
@testable import VibeChargeUI

/// Renders key views offscreen to PNGs for visual review. Only runs when `VC_UI_SNAPSHOT_DIR` is set
/// (e.g. `VC_UI_SNAPSHOT_DIR=build/ui-snapshots swift test --filter Snapshot`); nothing is written otherwise.
@Suite("Snapshots", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VC_UI_SNAPSHOT_DIR"] != nil))
@MainActor
struct SnapshotTests {
    let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VC_UI_SNAPSHOT_DIR"] ?? ".")

    /// SwiftUI-only content via ImageRenderer.
    func renderImage<V: View>(_ view: V, _ name: String, scheme: ColorScheme = .light) throws {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme)
            .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.97)))
        renderer.scale = 2
        guard let cg = renderer.cgImage else { Issue.record("no image for \(name)"); return }
        try write(NSBitmapImageRep(cgImage: cg), name)
    }

    /// AppKit-backed controls (Form, Toggle, Picker…) need a real view hierarchy: an offscreen, never-shown window.
    func renderHosted<V: View>(_ view: V, _ name: String, size: NSSize, scheme: ColorScheme = .light) throws {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { Issue.record("no rep \(name)"); return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try write(rep, name)
        window.close()
    }

    func write(_ rep: NSBitmapImageRep, _ name: String) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: dir.appendingPathComponent("\(name).png"))
    }

    func richClient(_ status: StatusSnapshot) -> FakeDaemonClient {
        FakeDaemonClient { r in
            switch r {
            case .history(let m, let since, let max):
                return .history(SimulatedExtras.series(m, now: Fixtures.now, since: since, maxPoints: max,
                    battery: BatteryTelemetry(percent: status.battery.percent, isCharging: true, externalConnected: true,
                                              temperatureC: 31.4, cycleCount: 412, maxCapacityPercent: 91)))
            case .apps:
                return .apps([EnergyApp(pid: 90_001, name: "Video Editor", bundleID: nil, energyImpact: 62.5, isBackground: false),
                              EnergyApp(pid: 90_002, name: "Web Browser", bundleID: nil, energyImpact: 21.3, isBackground: false)])
            case .powerMode:
                return .powerMode(PowerModeState(lowPowerOnBattery: true, lowPowerOnAdapter: false, supportsHighPower: true,
                                                 energyModeBattery: .low, energyModeAdapter: .high))
            case .scheduleList:
                return .schedule([ScheduleEntry(task: ScheduleTask(id: "a", name: "Monthly Calibration", action: .calibrate,
                                                                   start: Fixtures.now, recurrence: .monthly), nextRun: Fixtures.now)])
            default: return try FakeDaemonClient.standard(status: status)(r)
            }
        }
    }

    func model(_ status: StatusSnapshot, preset: PopoverPreset, lpm: Bool = false) async -> AppModel {
        let m = Fixtures.model(client: richClient(status), lowPower: lpm)
        m.settings.applyPreset(preset)
        m.dashboardVisible = true
        m.automationsVisible = true
        await m.refresh(force: true)
        return m
    }

    @Test func popoverPresets() async throws {
        for preset in PopoverPreset.allCases {
            let m = await model(Fixtures.status(state: .sailing, percent: 78, sailing: true, charging: false), preset: preset)
            try renderImage(PopoverView(model: m, router: WindowRouter(), scrollable: false), "popover-\(preset.rawValue)")
            try renderImage(PopoverView(model: m, router: WindowRouter(), scrollable: false), "popover-\(preset.rawValue)-dark", scheme: .dark)
        }
    }

    @Test func popoverStates() async throws {
        let cal = await model(Fixtures.status(state: .calibration, percent: 40, charging: false, calibration: .dischargeTo10,
                                              power: PowerFlow(adapterInW: 0, batteryW: -11, systemLoadW: 11)), preset: .minimalist)
        try renderImage(PopoverView(model: cal, router: WindowRouter(), scrollable: false), "popover-calibrating")

        let ro = Fixtures.model(client: FakeDaemonClient { r in
            r.isWrite ? .failure(DaemonFailure(.unsupported, "discharging is not available: the read-only backend is read-only on this Mac"))
                      : try FakeDaemonClient.standard(status: Fixtures.status(state: .pause, enforced: false, backend: "read-only"))(r)
        })
        await ro.refresh()
        await ro.discharge()
        try renderImage(PopoverView(model: ro, router: WindowRouter(), scrollable: false), "popover-readonly-unsupported")

        let down = Fixtures.model(client: ThrowingClient())
        await down.refresh()
        try renderImage(PopoverView(model: down, router: WindowRouter(), scrollable: false), "popover-unreachable")

        let edit = await model(Fixtures.status(), preset: .powerUser)
        try renderImage(PopoverView(model: edit, router: WindowRouter(), scrollable: false, editing: true), "popover-edit")

        let sleep = await model(Fixtures.status(state: .heatProtect, heatTripped: true, sleepUntil: Fixtures.now.addingTimeInterval(5400)), preset: .powerUser)
        try renderImage(PopoverView(model: sleep, router: WindowRouter(), scrollable: false), "popover-heat-sleep")

        let weak = await model(Fixtures.status(state: .pause, percent: 80, charging: false,
                                               power: PowerFlow(adapterInW: 30, batteryW: -14, systemLoadW: 44)), preset: .powerUser)
        try renderImage(PowerFlowWidget(model: weak).frame(width: 316).padding(), "powerflow-weak")
        let limit = await model(Fixtures.status(state: .pause, percent: 80, charging: false,
                                                power: PowerFlow(adapterInW: 14, batteryW: 0.3, systemLoadW: 14)), preset: .powerUser)
        try renderImage(PowerFlowWidget(model: limit).frame(width: 316).padding(), "powerflow-atlimit")
        let battery = await model(Fixtures.status(state: .unplugged, percent: 64, plugged: false, charging: false,
                                                  power: PowerFlow(adapterInW: 0, batteryW: -9.5, systemLoadW: 9.5)), preset: .powerUser)
        try renderImage(PowerFlowWidget(model: battery).frame(width: 316).padding(), "powerflow-onbattery")
        let full = await model(Fixtures.status(), preset: .minimalist, lpm: true)
        try renderImage(PowerModeWidget(model: full, widget: .powerMode(.full)).frame(width: 316).padding(), "powermode-full")
    }

    @Test func menuBarLabels() async throws {
        var rows: [AnyView] = []
        for style in MenuBarIconStyle.allCases {
            for state in [ChargeState.charging, .pause, .sailing, .discharging, .unplugged, .calibration] {
                let l = MenuBarLabelModel.make(status: Fixtures.status(state: state, percent: [.charging: 72, .pause: 80, .sailing: 77, .discharging: 55, .unplugged: 30, .calibration: 95][state] ?? 72,
                                                                       charging: state == .charging, calibration: state == .calibration ? .chargeToFull : nil),
                                               iconStyle: style, showPercentage: true, lpmTint: true,
                                               items: style == .none ? [.temperature, .power, .calibration] : [], spacing: 4,
                                               lowPowerMode: state == .unplugged)
                rows.append(AnyView(HStack {
                    Text("\(style.rawValue)/\(state.rawValue)").font(.caption).frame(width: 130, alignment: .leading)
                    MenuBarLabelContent(label: l)
                }))
            }
        }
        let wide = MenuBarLabelModel.make(status: Fixtures.status(state: .sailing, sailing: true), iconStyle: .battery,
                                          showPercentage: true, lpmTint: true, items: MenuBarItem.allCases, spacing: 12, lowPowerMode: false)
        rows.append(AnyView(MenuBarLabelContent(label: wide)))
        try renderImage(VStack(alignment: .leading, spacing: 4) { ForEach(rows.indices, id: \.self) { rows[$0] } }.padding(), "menubar-labels")
        // The image actually placed in the menu bar.
        let img = try #require(MenuBarLabel.render(wide, scale: 2))
        let rep = try #require(img.cgImage(forProposedRect: nil, context: nil, hints: nil).map(NSBitmapImageRep.init(cgImage:)))
        try write(rep, "menubar-rendered-template")
    }

    @Test func settingsSections() async throws {
        let m = await model(Fixtures.status(), preset: .powerUser)
        let reg = DaemonRegistrationModel(registration: DaemonRegistration(
            plistName: "com.example.vibecharge.daemon.plist", machServiceName: "com.example.vibecharge.daemon",
            handle: FakeServiceHandle(status: .requiresApproval), fileExists: { _ in false }, openLoginItems: {}))
        for section in SettingsSection.allCases {
            try renderHosted(SettingsSectionView(model: m, section: section, registration: reg), "settings-\(section.rawValue)", size: NSSize(width: 560, height: 900))
        }
        try renderHosted(SettingsView(model: m, selection: .batteryCare), "settings-window", size: NSSize(width: 560, height: 620))
    }

    @Test func dashboard() async throws {
        let m = await model(Fixtures.status(state: .charging), preset: .minimalist)
        try renderImage(DashboardView(model: m, scrollable: false, flowExpanded: true).frame(width: 640), "dashboard")
        try renderHosted(DashboardView(model: m, scrollable: true, flowExpanded: true), "dashboard-hosted", size: NSSize(width: 640, height: 900))
        let p = await model(Fixtures.status(), preset: .powerUser)
        try renderHosted(PopoverView(model: p, router: WindowRouter(), scrollable: true), "popover-hosted-poweruser", size: NSSize(width: 340, height: 720))
    }
}
