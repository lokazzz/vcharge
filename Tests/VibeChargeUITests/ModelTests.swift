import AppKit
import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeUI

@Suite("UISettings")
@MainActor
struct UISettingsTests {
    @Test func defaultsMatchPID() {
        let s = UISettings(defaults: Fixtures.defaults())
        #expect(s.iconStyle == .status)
        #expect(s.showPercentage)
        #expect(s.lpmTint)
        #expect(s.items.isEmpty)
        #expect(s.spacing == 4)
        #expect(s.updateInterval == 5)
        #expect(s.rightClick == .nothing)
        #expect(s.popoverLayout == PopoverPreset.minimalist.widgets)
        #expect(s.popoverShowPercentage)
        #expect(!s.showOnStartup)
        #expect(!s.showDockIcon)
    }

    @Test func keysAreExactlyThePIDKeys() {
        #expect(UIKey.all == ["ui.menubar.icon-style", "ui.menubar.show-percentage", "ui.menubar.lpm-tint", "ui.menubar.items",
                              "ui.menubar.spacing", "ui.menubar.update-interval", "ui.menubar.right-click", "ui.popover.layout",
                              "ui.popover.show-percentage", "ui.show-on-startup", "ui.show-dock-icon"])
        #expect(RightClickAction.allCases.map(\.rawValue) == ["nothing", "toggle-charging", "toggle-lpm", "like-left-click", "open-dashboard"])
        #expect(MenuBarIconStyle.allCases.map(\.rawValue) == ["logo", "status", "battery", "none"])
    }

    @Test func persistsUnderPIDKeys() {
        let d = Fixtures.defaults()
        let s = UISettings(defaults: d)
        s.iconStyle = .battery
        s.spacing = 9
        s.updateInterval = 12
        s.items = [.temperature, .cycles]
        s.rightClick = .openDashboard
        s.applyPreset(.powerUser)
        #expect(d.string(forKey: "ui.menubar.icon-style") == "battery")
        #expect(d.integer(forKey: "ui.menubar.spacing") == 9)
        #expect(d.integer(forKey: "ui.menubar.update-interval") == 12)
        #expect(d.stringArray(forKey: "ui.menubar.items") == ["battery.temperature", "health.cycles"])
        #expect(d.string(forKey: "ui.menubar.right-click") == "open-dashboard")
        #expect(d.stringArray(forKey: "ui.popover.layout")?.first == "status")
        let reloaded = UISettings(defaults: d)
        #expect(reloaded.iconStyle == .battery)
        #expect(reloaded.items == [.temperature, .cycles])
        #expect(reloaded.popoverLayout == PopoverPreset.powerUser.widgets)
    }

    @Test func clampsRanges() {
        let d = Fixtures.defaults()
        let s = UISettings(defaults: d)
        s.spacing = 99
        #expect(s.spacing == 20)
        s.spacing = -3
        #expect(s.spacing == 0)
        s.updateInterval = 1
        #expect(s.updateInterval == 2)
        s.updateInterval = 60
        #expect(s.updateInterval == 20)
        #expect(d.integer(forKey: UIKey.updateInterval) == 20)
    }

    @Test func invalidStoredValuesFallBack() {
        let d = Fixtures.defaults()
        d.set("rainbow", forKey: UIKey.iconStyle)
        d.set(500, forKey: UIKey.spacing)
        d.set(0, forKey: UIKey.updateInterval)
        d.set(["health.cycles", "bogus", "health.cycles"], forKey: UIKey.items)
        d.set(["graph.temperature", "nope", "calibration", "graph.temperature", "power-mode:compact"], forKey: UIKey.popoverLayout)
        d.set("sideways", forKey: UIKey.rightClick)
        let s = UISettings(defaults: d)
        #expect(s.iconStyle == .status)
        #expect(s.spacing == 20)
        #expect(s.updateInterval == 2)
        #expect(s.items == [.cycles])
        #expect(s.popoverLayout == [PopoverWidget(.temperatureGraph), .powerMode(.compact)])
        #expect(s.rightClick == .nothing)
    }

    @Test func noIconAndNoPercentageForcesDockAndStartup() {
        let d = Fixtures.defaults()
        let s = UISettings(defaults: d)
        s.iconStyle = .none
        #expect(!s.isVisibilityForced)
        #expect(!s.showDockIcon)
        s.showPercentage = false
        #expect(s.isVisibilityForced)
        #expect(s.showDockIcon && s.showOnStartup)
        #expect(s.effectiveShowDockIcon && s.effectiveShowOnStartup)
        #expect(d.bool(forKey: UIKey.showDockIcon) && d.bool(forKey: UIKey.showOnStartup))
        // Can't be turned off while forced.
        s.showDockIcon = false
        s.showOnStartup = false
        #expect(s.showDockIcon && s.showOnStartup)
        // Once an icon is back, the user may turn them off again.
        s.iconStyle = .logo
        s.showDockIcon = false
        #expect(!s.showDockIcon)
    }

    @Test func forcedRuleAppliedOnLoad() {
        let d = Fixtures.defaults()
        d.set("none", forKey: UIKey.iconStyle)
        d.set(false, forKey: UIKey.showPercentage)
        let s = UISettings(defaults: d)
        #expect(s.showDockIcon && s.showOnStartup)
        #expect(d.bool(forKey: UIKey.showDockIcon))
    }

    @Test func resetAndClearAll() {
        let s = UISettings(defaults: Fixtures.defaults())
        s.items = [.cycles, .power]
        s.iconStyle = .logo
        s.spacing = 10
        s.clearMenuBarItems()
        #expect(s.items.isEmpty)
        #expect(s.iconStyle == .logo)
        s.items = [.cycles]
        s.resetMenuBar()
        #expect(s.items.isEmpty && s.iconStyle == .status && s.spacing == 4)
    }

    @Test func layoutEditing() {
        let s = UISettings(defaults: Fixtures.defaults())
        s.popoverLayout = []
        s.addWidget(.status)
        s.addWidget(.powerFlow)
        s.addWidget(.status) // duplicate ignored
        s.addWidget(.calibration) // automatic widget can't be placed
        #expect(s.popoverLayout.map(\.kind) == [.status, .powerFlow])
        s.moveWidget(.powerFlow, by: -1)
        #expect(s.popoverLayout.map(\.kind) == [.powerFlow, .status])
        s.moveWidget(.powerFlow, by: -1) // already first
        #expect(s.popoverLayout.map(\.kind) == [.powerFlow, .status])
        s.addWidget(.sleepControl)
        s.moveWidgets(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(s.popoverLayout.map(\.kind) == [.sleepControl, .powerFlow, .status])
        s.removeWidget(.powerFlow)
        #expect(s.popoverLayout.map(\.kind) == [.sleepControl, .status])
        s.addWidget(.powerMode)
        s.updateWidget(.powerMode(.compact))
        #expect(s.widget(.powerMode)?.powerModeStyle == .compact)
    }

    @Test func toggleItem() {
        let s = UISettings(defaults: Fixtures.defaults())
        s.toggleItem(.temperature)
        s.toggleItem(.cycles)
        s.toggleItem(.temperature)
        #expect(s.items == [.cycles])
    }
}

@Suite("Popover layout")
struct PopoverLayoutTests {
    @Test func presetsAreExactlyAsProposed() {
        #expect(PopoverPreset.allCases.map(\.title) == ["Minimalist", "Health Focused", "Power User"])
        #expect(PopoverPreset.minimalist.widgets.map(\.serialized) == ["status"])
        #expect(PopoverPreset.healthFocused.widgets.map(\.serialized) == [
            "status", "specifications:percent+hardware-percent+temperature+max-capacity+cycles",
            "graph.max-capacity", "graph.cycle-count", "graph.temperature"])
        #expect(PopoverPreset.powerUser.widgets.map(\.serialized) == [
            "status", "power-flow", "specifications:percent+hardware-percent+temperature+time+power+adapter+system-load",
            "power-mode:compact", "sleep-control", "high-usage-apps", "graph.battery-level", "graph.power-consumption"])
    }

    @Test func catalogMatchesPIDF23() {
        let widgets = PopoverWidgetKind.placeable.filter { !$0.isGraph }.map(\.title)
        let graphs = PopoverWidgetKind.placeable.filter(\.isGraph).map(\.title)
        #expect(widgets == ["Specifications", "Power Flow", "High Usage Apps", "Power Mode", "Status", "Sleep Control"])
        #expect(graphs == ["Battery Level", "Temperature", "Power Consumption", "Max Capacity", "Cycle Count"])
        for preset in PopoverPreset.allCases {
            #expect(PopoverPreset.matching(preset.widgets) == preset)
            #expect(Set(preset.widgets.map(\.kind)).count == preset.widgets.count)
        }
    }

    @Test func serializationRoundTrips() {
        let all: [PopoverWidget] = [.specifications([.cycles, .voltage]), .powerMode(.full), .powerMode(.compact), PopoverWidget(.cycleCountGraph)]
        for w in all { #expect(PopoverWidget(serialized: w.serialized) == w) }
        #expect(PopoverWidget.specifications(SpecificationRow.defaultRows).serialized == "specifications")
        #expect(PopoverWidget(serialized: "specifications")?.specificationRows == SpecificationRow.defaultRows)
        #expect(PopoverWidget(serialized: "calibration") == nil)
        #expect(PopoverWidget(serialized: "unknown") == nil)
    }

    @Test func calibrationComposedAutomatically() {
        let layout = PopoverPreset.minimalist.widgets
        #expect(PopoverComposer.widgets(layout: layout, status: Fixtures.status()) == layout)
        #expect(PopoverComposer.widgets(layout: layout, status: Fixtures.status(calibration: .chargeToFull)).first?.kind == .calibration)
        #expect(PopoverComposer.widgets(layout: layout, status: Fixtures.status(macOSCalibration: true)).first?.kind == .calibration)
    }
}

@Suite("Menu bar label")
struct MenuBarLabelTests {
    private func label(_ state: ChargeState = .charging, style: MenuBarIconStyle, pct: Bool = true, tint: Bool = true,
                       items: [MenuBarItem] = [], lpm: Bool = false, status: StatusSnapshot? = nil) -> MenuBarLabelModel {
        MenuBarLabelModel.make(status: status ?? Fixtures.status(state: state), iconStyle: style, showPercentage: pct,
                               lpmTint: tint, items: items, spacing: 4, lowPowerMode: lpm)
    }

    @Test func statusStyleHasOneSymbolPerState() {
        let expected: [ChargeState: String] = [
            .charging: "bolt.fill", .pause: "pause.circle.fill", .sailing: "wind", .discharging: "arrow.down.circle.fill",
            .topup: "arrow.up.circle.fill", .heatProtect: "thermometer", .calibration: "gauge",
            .macosCalibration: "exclamationmark.circle.fill", .unplugged: "battery.75", .exit: "xmark.circle"]
        for state in ChargeState.allCases {
            let l = label(state, style: .status)
            #expect(l.symbolName == expected[state], "\(state)")
            #expect(l.percentageText == "72%")
        }
        #expect(Set(expected.values).count == ChargeState.allCases.count)
    }

    @Test func allSymbolsExistInSFSymbols() {
        var names = ChargeState.allCases.map(MenuBarLabelModel.statusSymbol(for:))
        names += [0, 20, 50, 80, 100].map { MenuBarLabelModel.batterySymbol(percent: $0, charging: false) }
        names += [MenuBarLabelModel.batterySymbol(percent: 50, charging: true), MenuBarLabelModel.logoSymbol, MenuBarLabelModel.unreachableSymbol]
        names += PopoverWidgetKind.allCases.map(\.symbol)
        for n in names { #expect(NSImage(systemSymbolName: n, accessibilityDescription: nil) != nil, "\(n)") }
    }

    @Test func batteryStyleFollowsLevel() {
        #expect(label(style: .battery, status: Fixtures.status(percent: 10, charging: false)).symbolName == "battery.0")
        #expect(label(style: .battery, status: Fixtures.status(percent: 30, charging: false)).symbolName == "battery.25")
        #expect(label(style: .battery, status: Fixtures.status(percent: 55, charging: false)).symbolName == "battery.50")
        #expect(label(style: .battery, status: Fixtures.status(percent: 80, charging: false)).symbolName == "battery.75")
        #expect(label(style: .battery, status: Fixtures.status(percent: 95, charging: false)).symbolName == "battery.100")
        #expect(label(style: .battery, status: Fixtures.status(percent: 55, charging: true)).symbolName == "battery.100.bolt")
    }

    @Test func logoAndNoneStyles() {
        #expect(label(.discharging, style: .logo).symbolName == MenuBarLabelModel.logoSymbol)
        let none = label(style: .none)
        #expect(none.symbolName == nil)
        #expect(none.plainText == "72%")
        let empty = label(style: .none, pct: false)
        #expect(empty.isEmpty)
    }

    @Test func lowPowerTint() {
        #expect(label(style: .status, lpm: true).tinted)
        #expect(!label(style: .status, tint: false, lpm: true).tinted)
        #expect(!label(style: .status, lpm: false).tinted)
        #expect(!label(style: .none, lpm: true).tinted) // nothing to tint
    }

    @Test func itemsRenderCompactText() {
        let s = Fixtures.status(state: .sailing, sailing: true)
        let all = MenuBarItem.allCases
        let l = label(style: .status, items: all, status: s)
        // Status items other than the active mode are hidden.
        #expect(l.items == ["♥91%", "3990 mAh", "--", "412 cyc", "HW 70%", "31.4°C", "1:05", "1.80 A", "12.61 V", "23 W", "12 W",
                            "--", "--", "35 W", "Sail"])
        #expect(l.spacing == 4)
        let cal = label(.calibration, style: .status, items: [.calibration, .topUp, .heatProtection],
                        status: Fixtures.status(state: .calibration, calibration: .dischargeTo10, heatTripped: true))
        #expect(cal.items == ["Cal 2/3", "Heat"])
        #expect(label(.macosCalibration, style: .status, items: [.calibration], status: Fixtures.status(state: .macosCalibration, macOSCalibration: true)).items == ["macOS Cal"])
        #expect(label(.topup, style: .status, items: [.topUp]).items == ["Top Up"])
    }

    @Test func catalogMatchesPIDF22() {
        #expect(MenuBarItem.Group.health.items.map(\.title) == ["Max Capacity", "macOS Capacity", "Condition", "Cycles"])
        #expect(MenuBarItem.Group.specs.items.map(\.title) == ["Hardware %", "Temperature", "Time to Full/Remaining", "Current", "Voltage", "Power", "System Load"])
        #expect(MenuBarItem.Group.adapter.items.map(\.title) == ["Adapter Current", "Adapter Voltage", "Adapter Power"])
        #expect(MenuBarItem.Group.status.items.map(\.title) == ["Calibration", "Heat Protection", "Sailing", "Top Up"])
    }

    @Test func unreachableLabel() {
        let l = MenuBarLabelModel.make(status: nil, iconStyle: .battery, showPercentage: true, lpmTint: true,
                                       items: [.temperature], spacing: 30, lowPowerMode: false)
        #expect(l.symbolName == MenuBarLabelModel.unreachableSymbol)
        #expect(l.percentageText == "--")
        #expect(l.items.isEmpty)
        #expect(l.spacing == 20)
        #expect(l.accessibilityLabel.contains("unreachable"))
    }

    @Test func formatting() {
        #expect(Fmt.watts(4.25) == "4.2 W" || Fmt.watts(4.25) == "4.3 W")
        #expect(Fmt.watts(18.2) == "18 W")
        #expect(Fmt.watts(nil) == "--")
        #expect(Fmt.duration(minutes: 125) == "2:05")
        #expect(Fmt.countdown(seconds: 3 * 3600 + 5 * 60) == "3h 05m")
        #expect(Fmt.countdown(seconds: 1800) == "30m")
        #expect(Fmt.temperature(31.44) == "31.4°C")
    }
}

@Suite("Power flow geometry")
struct PowerFlowGeometryTests {
    @Test func charging() {
        let g = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 40, batteryW: 25, systemLoadW: 15), adapterConnected: true, maxWidth: 20)
        #expect(g.state == .charging)
        #expect(g.stream(.charger, .battery)?.watts == 25)
        #expect(g.stream(.charger, .mac)?.watts == 15)
        #expect(g.stream(.charger, .battery)?.width == 20)
        #expect(g.stream(.charger, .mac)?.width == 12) // 20 × 15/25
        #expect(g.stream(.battery, .mac) == nil)
    }

    @Test func atLimitBypassesBattery() {
        let g = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 18, batteryW: 0.2, systemLoadW: 18), adapterConnected: true)
        #expect(g.state == .atLimit)
        #expect(g.streams.map(\.id) == ["charger->mac"])
        #expect(g.streams.first?.width == 14)
    }

    @Test func onBattery() {
        let g = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 0, batteryW: -9, systemLoadW: 9), adapterConnected: false)
        #expect(g.state == .onBattery)
        #expect(g.streams.map(\.id) == ["battery->mac"])
        #expect(g.stream(.battery, .mac)?.watts == 9)
        // Adapter disabled during discharge counts as on battery.
        #expect(PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 0.3, batteryW: -12, systemLoadW: 12), adapterConnected: true).state == .onBattery)
    }

    @Test func chargerTooWeak() {
        let g = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 30, batteryW: -15, systemLoadW: 45), adapterConnected: true, maxWidth: 10)
        #expect(g.state == .chargerTooWeak)
        #expect(g.stream(.charger, .mac)?.watts == 30)
        #expect(g.stream(.battery, .mac)?.watts == 15)
        #expect(g.stream(.charger, .mac)?.width == 10)
        #expect(g.stream(.battery, .mac)?.width == 5)
    }

    @Test func streamsUnderOneWattAreHidden() {
        // Charging at 0.8 W: the charger→battery stream is hidden but the state is still determined.
        let trickle = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 12, batteryW: 0.8, systemLoadW: 11.2), adapterConnected: true)
        #expect(trickle.state == .atLimit)
        #expect(trickle.streams.allSatisfy { $0.watts >= 1 })
        let tiny = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 20, batteryW: 19.5, systemLoadW: 0.5), adapterConnected: true)
        #expect(tiny.state == .charging)
        #expect(tiny.streams.map(\.id) == ["charger->battery"])
        let idle = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 0, batteryW: -0.4, systemLoadW: 0.4), adapterConnected: false)
        #expect(idle.streams.isEmpty)
    }

    @Test func widthsAreProportionalToWatts() {
        let g = PowerFlowGeometry.make(flow: PowerFlow(adapterInW: 100, batteryW: 60, systemLoadW: 40), adapterConnected: true, maxWidth: 30)
        let a = g.stream(.charger, .battery)!, b = g.stream(.charger, .mac)!
        #expect(abs(a.width / b.width - a.watts / b.watts) < 1e-9)
    }

    @Test func fromStatus() {
        #expect(PowerFlowGeometry.make(status: Fixtures.status(power: nil)) == nil)
        #expect(PowerFlowGeometry.make(status: Fixtures.status())?.state == .charging)
    }
}
