import SwiftUI
import VibeChargeCore

public enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general, appearance, batteryCare, automations
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .batteryCare: "Battery Care"
        case .automations: "Automations"
        }
    }
    public var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .batteryCare: "battery.100.bolt"
        case .automations: "calendar.badge.clock"
        }
    }
}

/// Settings window (PID "Cross-cutting UI"). Battery Care and Automations edit daemon settings via
/// `.configSet` / schedule requests; Appearance edits the per-user `ui.*` keys.
public struct SettingsView: View {
    @ObservedObject var model: AppModel
    let registration: DaemonRegistrationModel?
    @State private var selection: SettingsSection

    public init(model: AppModel, registration: DaemonRegistrationModel? = nil, selection: SettingsSection = .general) {
        self.model = model
        self.registration = registration
        self._selection = State(initialValue: selection)
    }

    public var body: some View {
        TabView(selection: $selection) {
            ForEach(SettingsSection.allCases) { section in
                SettingsSectionView(model: model, section: section, registration: registration)
                    .tabItem { Label(section.title, systemImage: section.symbol) }
                    .tag(section)
            }
        }
        .frame(width: 560, height: 620)
        .task { await model.refresh(force: true) }
    }
}

public struct SettingsSectionView: View {
    @ObservedObject var model: AppModel
    let section: SettingsSection
    let registration: DaemonRegistrationModel?

    public init(model: AppModel, section: SettingsSection, registration: DaemonRegistrationModel? = nil) {
        self.model = model; self.section = section; self.registration = registration
    }

    public var body: some View {
        VStack(spacing: 0) {
            ModelBanners(model: model).padding(.horizontal, 16).padding(.top, 10)
            Form {
                switch section {
                case .general:
                    if let registration { DaemonRegistrationSection(registration: registration) }
                    GeneralSettings(model: model)
                case .appearance: AppearanceSettings(model: model, settings: model.settings)
                case .batteryCare: BatteryCareSettings(model: model)
                case .automations: AutomationSettings(model: model)
                }
            }
            .formStyle(.grouped)
        }
    }
}

// MARK: - Daemon-backed setting row

/// One daemon setting, rendered from the settings catalogue so every row maps 1:1 to a config key (PID O2).
struct ConfigRow: View {
    @ObservedObject var model: AppModel
    let key: String
    var title: String?
    var footnote: String?

    var body: some View {
        if let d = SettingsCatalogue.descriptor(key) {
            let value = model.configValue(key) ?? d.defaultValue
            let label = title ?? d.summary
            VStack(alignment: .leading, spacing: 2) {
                control(d, value: value, label: label)
                if let footnote { Text(footnote).font(.caption).foregroundStyle(.secondary) }
            }
            .disabled(model.config.isEmpty || !model.connection.isConnected)
            .help("\(key) (\(d.feature))")
        } else {
            Text("Unknown setting \(key)").foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func control(_ d: SettingDescriptor, value: SettingValue, label: String) -> some View {
        switch d.kind {
        case .bool:
            Toggle(label, isOn: Binding(get: { value == .bool(true) },
                                        set: { on in Task { await model.setConfig(key, on ? "on" : "off") } }))
        case .int(let range, let unit):
            let current = Int(value.text) ?? range.lowerBound
            Stepper(value: Binding(get: { current }, set: { v in Task { await model.setConfig(key, String(v)) } }), in: range) {
                LabeledContent(label, value: "\(current)\(unit.map { $0 == "%" ? "%" : " \($0)" } ?? "")")
            }
        case .enumeration(let values):
            Picker(label, selection: Binding(get: { value.text }, set: { v in Task { await model.setConfig(key, v) } })) {
                ForEach(values, id: \.self) { Text(EnumTitles.title($0)).tag($0) }
            }
        case .list:
            LabeledContent(label, value: value.text.isEmpty ? "none" : value.text)
        }
    }
}

enum EnumTitles {
    static func title(_ raw: String) -> String {
        if let p = LowPowerModePolicy(rawValue: raw) { return p.title }
        if let m = EnergyMode(rawValue: raw) { return m.title }
        switch raw {
        case "discharge-to-limit": return "Discharge to limit"
        case "continue-calibration": return "Continue calibration"
        case "normal": return "Normal"
        case "off-during-sleep": return "Off during sleep"
        case "follow-macos": return "Follow macOS"
        case "never": return "Never"
        case "low": return "Low"
        case "medium": return "Medium (macOS default)"
        case "high": return "High"
        default: return raw
        }
    }
}

// MARK: - General

/// SMAppService daemon registration (status, approval, register).
struct DaemonRegistrationSection: View {
    @ObservedObject var registration: DaemonRegistrationModel

    var body: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 8, height: 8)
                    Text(registration.status.title)
                }
            }
            switch registration.status {
            case .requiresApproval:
                Text("Allow VibeCharge in System Settings → General → Login Items so it can control charging.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open Login Items…") { registration.openLoginItems() }
            case .notRegistered, .notFound:
                Button("Register Background Service") { registration.register() }
            case .unavailable(let reason):
                Text(reason).font(.caption).foregroundStyle(.secondary)
            case .enabled, .installedByPackage:
                EmptyView()
            }
            if let error = registration.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Background Service")
        }
        .onAppear { registration.refresh() }
    }

    private var color: Color {
        switch registration.status {
        case .enabled, .installedByPackage: .green
        case .requiresApproval: .orange
        case .notRegistered, .notFound: .red
        case .unavailable: .gray
        }
    }
}

struct GeneralSettings: View {
    @ObservedObject var model: AppModel
    @State private var removeSettings = true
    @State private var removeHistory = true
    @State private var removeDaemon = true

    var body: some View {
        Section("About") {
            LabeledContent("VibeCharge", value: BuildIdentity.version)
            LabeledContent("Daemon", value: model.status.map { "\($0.daemon.version) · \($0.daemon.backend)" } ?? "not reachable")
            LabeledContent("Charging control", value: model.status.map { $0.enforced ? "Enabled" : "Read-only on this Mac" } ?? Fmt.missing)
            LabeledContent("Licence", value: "None needed: every feature is free")
        }
        Section("Daemon Settings") {
            ConfigRow(model: model, key: "persist-when-closed", title: "Keep the limit when VibeCharge is closed")
            ConfigRow(model: model, key: "security.require-sudo", title: "Only allow changes with sudo")
            ConfigRow(model: model, key: "security.allowed-users", title: "Users allowed to make changes")
        }
        Section {
            Toggle("VibeCharge settings", isOn: $removeSettings)
            Toggle("Battery history", isOn: $removeHistory)
            Toggle("Background service (restores charging defaults first)", isOn: $removeDaemon)
            Button("Remove VibeCharge…") {
                model.banner = Banner(kind: .info, title: "Uninstaller not included in this build",
                                      message: "Removal is provided by the installer package. Nothing was changed.")
            }
        } header: {
            Text("Remove VibeCharge")
        } footer: {
            Text("Charging, the adapter and the MagSafe LED are always returned to macOS control before the service is removed.")
        }
    }
}

// MARK: - Appearance

struct AppearanceSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: UISettings

    var body: some View {
        Section("Menu Bar") {
            HStack {
                Text("Preview")
                Spacer()
                MenuBarLabelContent(label: model.menuBarLabel)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
            }
            Picker("Icon", selection: $settings.iconStyle) {
                ForEach(MenuBarIconStyle.allCases) { Text($0.title).tag($0) }
            }
            Toggle("Show percentage", isOn: $settings.showPercentage)
            Toggle("Tint icon in Low Power Mode", isOn: $settings.lpmTint)
            Stepper(value: $settings.spacing, in: UIDefaults.spacingRange) {
                LabeledContent("Item spacing", value: "\(settings.spacing)")
            }
            Stepper(value: $settings.updateInterval, in: UIDefaults.updateIntervalRange) {
                LabeledContent("Update interval", value: "\(settings.updateInterval) s")
            }
            Picker("Right-click action", selection: $settings.rightClick) {
                ForEach(RightClickAction.allCases) { Text($0.title).tag($0) }
            }
            HStack {
                Spacer()
                Button("Clear All") { settings.clearMenuBarItems() }
                Button("Reset") { settings.resetMenuBar() }
            }
        }
        ForEach(MenuBarItem.Group.allCases) { group in
            Section("Menu Bar Items: \(group.rawValue)") {
                ForEach(group.items) { item in
                    Toggle(item.title, isOn: Binding(get: { settings.items.contains(item) }, set: { _ in settings.toggleItem(item) }))
                }
            }
        }
        Section("Popover") {
            Picker("Layout preset", selection: Binding(get: { PopoverPreset.matching(settings.popoverLayout)?.rawValue ?? "custom" },
                                                       set: { if let p = PopoverPreset(rawValue: $0) { settings.applyPreset(p) } })) {
                ForEach(PopoverPreset.allCases) { Text($0.title).tag($0.rawValue) }
                Text("Custom").tag("custom")
            }
            LabeledContent("Widgets", value: settings.popoverLayout.map(\.kind.title).joined(separator: ", ").ifEmpty("none"))
            Toggle("Show percentage in popover", isOn: $settings.popoverShowPercentage)
            Text("Use the pencil button in the popover to add, remove and reorder widgets.").font(.caption).foregroundStyle(.secondary)
        }
        Section {
            Toggle("Show Dock icon", isOn: $settings.showDockIcon).disabled(settings.isVisibilityForced)
            Toggle("Show on startup", isOn: $settings.showOnStartup).disabled(settings.isVisibilityForced)
            if settings.isVisibilityForced {
                Text("With no menu bar icon and no percentage, the Dock icon and Show on startup stay on so you can still open VibeCharge.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("Other") }
        Section("MagSafe LED") {
            ConfigRow(model: model, key: "led.indicate-limit", title: "Indicate charge limit")
            ConfigRow(model: model, key: "led.blink-on-discharge", title: "Blink orange during discharge")
            ConfigRow(model: model, key: "led.mode", title: "LED setting")
        }
    }
}

// MARK: - Battery Care

struct BatteryCareSettings: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("Charge Control") {
            ConfigRow(model: model, key: "limit", title: "Charge limit")
            ConfigRow(model: model, key: "limit.allow-below-80", title: "Allow charge limits below 80%",
                      footnote: "Has no effect on macOS 26.4+ Apple silicon until a mechanism for limits below 80% is available.")
            ConfigRow(model: model, key: "auto-discharge", title: "Automatic discharge")
            ConfigRow(model: model, key: "sailing.enabled", title: "Sailing mode")
            ConfigRow(model: model, key: "sailing.interval", title: "Sailing range")
            ConfigRow(model: model, key: "heat.enabled", title: "Heat protection")
            ConfigRow(model: model, key: "heat.max-temp", title: "Maximum temperature")
            ConfigRow(model: model, key: "calibration.after-macos", title: "After macOS calibration")
            if model.status?.daemon.backend.lowercased().contains("intel") == true {
                ConfigRow(model: model, key: "intel-mode", title: "Intel Mode (write limit to firmware)")
            }
            ConfigRow(model: model, key: "safety.critical-floor", title: "Critical floor")
        }
        Section("Sleep Behavior") {
            ConfigRow(model: model, key: "sleep.until-limit", title: "Disable sleep until charge limit")
            ConfigRow(model: model, key: "sleep.until-limit.display-sleep", title: "Allow display sleep and screen saver")
            ConfigRow(model: model, key: "sleep.until-limit.mute-when-display-off", title: "Mute when display is off and sleep is disabled")
            ConfigRow(model: model, key: "sleep.until-limit.lock-on-lid-close", title: "Lock screen when lid closed while sleep disabled",
                      footnote: "Not available yet: macOS has no public API to lock the screen.")
            ConfigRow(model: model, key: "sleep.stop-charging", title: "Stop charging when sleeping")
            ConfigRow(model: model, key: "sleep.reenable-at", title: "Re-enable sleep at")
            ConfigRow(model: model, key: "sleep.reenable-when-unplugged", title: "Re-enable sleep when unplugged")
        }
        Section("Energy Use") {
            ConfigRow(model: model, key: "power-mode.lpm", title: "Low Power Mode")
            if model.powerMode?.supportsHighPower ?? true {
                ConfigRow(model: model, key: "power-mode.battery", title: "Energy mode on battery")
                ConfigRow(model: model, key: "power-mode.adapter", title: "Energy mode on adapter")
            }
            ConfigRow(model: model, key: "apps.threshold", title: "Show apps using at least")
            ConfigRow(model: model, key: "apps.include-background", title: "Include background processes")
        }
    }
}

// MARK: - Automations

struct AutomationSettings: View {
    @ObservedObject var model: AppModel
    @State private var draft = ScheduleDraft()

    var body: some View {
        Section("Schedule") {
            switch model.availability(of: .schedule) {
            case .unavailable(let message): UnavailableView(message: message)
            default:
                if model.schedule.isEmpty {
                    Text("No scheduled tasks").foregroundStyle(.secondary)
                }
                ForEach(model.schedule, id: \.task.id) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ScheduleDraft.describe(entry.task.action))
                            Text("\(entry.task.recurrence.title) · next \(entry.nextRun.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "never")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("Active", isOn: Binding(get: { entry.task.active },
                                                       set: { v in Task { await model.setScheduleActive(id: entry.task.id, active: v) } }))
                            .labelsHidden()
                        Button(role: .destructive) { Task { await model.removeSchedule(id: entry.task.id) } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        Section("Add Task") {
            Picker("Action", selection: $draft.action) {
                ForEach(ScheduleDraft.ActionKind.allCases) { Text($0.title).tag($0) }
            }
            if draft.action.needsValue {
                Stepper(value: $draft.value, in: 20...100) { LabeledContent("Value", value: "\(draft.value)%") }
            }
            DatePicker("First run", selection: $draft.start)
            Picker("Repeat", selection: $draft.recurrence) {
                ForEach(Recurrence.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            HStack {
                Button("Monthly Calibration") { Task { await model.addSchedule(ScheduleDraft.template(.monthly)) } }
                Button("Biweekly Calibration") { Task { await model.addSchedule(ScheduleDraft.template(.biweekly)) } }
                Spacer()
                Button("Add") { Task { await model.addSchedule(draft.task) } }.keyboardShortcut(.defaultAction)
            }
        }
        Section("Schedule Options") {
            ConfigRow(model: model, key: "schedule.catch-up", title: "Catch up on missed tasks")
            ConfigRow(model: model, key: "schedule.wake", title: "Wake the Mac for scheduled tasks")
        }
        Section {
            ForEach(ShortcutsCatalog.actions, id: \.self) { Text($0) }
        } header: {
            Text("Shortcuts")
        } footer: {
            Text("Open the Shortcuts app and search for VibeCharge. Every action is also available as a `vcharge` command.")
        }
        .onAppear { model.automationsVisible = true; Task { await model.fetch(.schedule) } }
        .onDisappear { model.automationsVisible = false }
    }
}

enum ShortcutsCatalog {
    static let actions = ["Enable/Disable High Power Mode", "Enable/Disable Low Power Mode", "Get Battery Percentage",
                          "Get Charge Limit", "Get State", "Get Temperature", "Pause Charging", "Set Charge Limit",
                          "Start Discharge", "Top Up", "Set MagSafe LED", "Start Calibration"]
}

extension Recurrence {
    var title: String {
        switch self {
        case .once: "Once"
        case .daily: "Daily"
        case .weekdays: "Weekdays"
        case .weekly: "Weekly"
        case .biweekly: "Every 2 Weeks"
        case .monthly: "Monthly"
        case .yearly: "Yearly"
        }
    }
}

/// Form state for a new schedule task (PID F08).
struct ScheduleDraft {
    enum ActionKind: String, CaseIterable, Identifiable {
        case setLimit, calibrate, topUp, pause, discharge, lpmOn, lpmOff
        var id: String { rawValue }
        var title: String {
            switch self {
            case .setLimit: "Set Charge Limit"
            case .calibrate: "Start Calibration"
            case .topUp: "Top Up"
            case .pause: "Pause Charging"
            case .discharge: "Discharge to"
            case .lpmOn: "Enable Low Power Mode"
            case .lpmOff: "Disable Low Power Mode"
            }
        }
        var needsValue: Bool { self == .setLimit || self == .discharge }
    }

    var action: ActionKind = .setLimit
    var value = 80
    var start = Date().addingTimeInterval(3600)
    var recurrence: Recurrence = .once

    var task: ScheduleTask {
        let a: ScheduleAction = switch action {
        case .setLimit: .setLimit(value)
        case .calibrate: .calibrate
        case .topUp: .topUp
        case .pause: .pause
        case .discharge: .dischargeTo(value)
        case .lpmOn: .lowPowerOn
        case .lpmOff: .lowPowerOff
        }
        return ScheduleTask(action: a, start: start, recurrence: recurrence)
    }

    static func template(_ recurrence: Recurrence) -> ScheduleTask {
        let start = Calendar.current.nextDate(after: Date(), matching: DateComponents(hour: 10, minute: 0), matchingPolicy: .nextTime) ?? Date()
        return ScheduleTask(name: recurrence == .monthly ? "Monthly Calibration" : "Biweekly Calibration",
                            action: .calibrate, start: start, recurrence: recurrence)
    }

    static func describe(_ a: ScheduleAction) -> String {
        switch a {
        case .setLimit(let n): "Set charge limit to \(n)%"
        case .calibrate: "Start calibration"
        case .topUp: "Top up"
        case .pause: "Pause charging"
        case .dischargeTo(let n): "Discharge to \(n)%"
        case .lowPowerOn: "Enable Low Power Mode"
        case .lowPowerOff: "Disable Low Power Mode"
        }
    }
}
