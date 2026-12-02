import Foundation
import Combine

// Per-user UI settings (PID §6.4 `ui.*` keys). These are owned by the app and stored in the user's
// UserDefaults; every other setting is system-wide and owned by the daemon.

public enum MenuBarIconStyle: String, CaseIterable, Sendable, Identifiable {
    case logo, status, battery, none
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .logo: "Logo"
        case .status: "Status"
        case .battery: "Battery"
        case .none: "None"
        }
    }
}

public enum RightClickAction: String, CaseIterable, Sendable, Identifiable {
    case nothing
    case toggleCharging = "toggle-charging"
    case toggleLPM = "toggle-lpm"
    case likeLeftClick = "like-left-click"
    case openDashboard = "open-dashboard"
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .nothing: "Nothing"
        case .toggleCharging: "Start/Stop Charging"
        case .toggleLPM: "Toggle Low Power Mode"
        case .likeLeftClick: "Like Left Click"
        case .openDashboard: "Open Dashboard"
        }
    }
}

/// The exact UserDefaults keys (PID §6.4).
public enum UIKey {
    public static let iconStyle = "ui.menubar.icon-style"
    public static let showPercentage = "ui.menubar.show-percentage"
    public static let lpmTint = "ui.menubar.lpm-tint"
    public static let items = "ui.menubar.items"
    public static let spacing = "ui.menubar.spacing"
    public static let updateInterval = "ui.menubar.update-interval"
    public static let rightClick = "ui.menubar.right-click"
    public static let popoverLayout = "ui.popover.layout"
    public static let popoverShowPercentage = "ui.popover.show-percentage"
    public static let showOnStartup = "ui.show-on-startup"
    public static let showDockIcon = "ui.show-dock-icon"

    public static let all = [iconStyle, showPercentage, lpmTint, items, spacing, updateInterval, rightClick,
                             popoverLayout, popoverShowPercentage, showOnStartup, showDockIcon]
}

/// Defaults and valid ranges (PID §6.4).
public enum UIDefaults {
    public static let iconStyle = MenuBarIconStyle.status
    public static let showPercentage = true
    public static let lpmTint = true
    public static let items: [MenuBarItem] = []
    public static let spacingRange = 0...20
    public static let spacing = 4
    public static let updateIntervalRange = 2...20
    public static let updateInterval = 5
    public static let rightClick = RightClickAction.nothing
    public static let popoverLayout = PopoverPreset.minimalist.widgets
    public static let popoverShowPercentage = true
    public static let showOnStartup = false
    public static let showDockIcon = false
}

/// Where `ui.*` values are stored. `UserDefaults` in the app; an in-memory store in tests.
public protocol UISettingsStorage: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: UISettingsStorage {}

@MainActor
public final class UISettings: ObservableObject {
    private let defaults: UISettingsStorage

    @Published public var iconStyle: MenuBarIconStyle { didSet { save(UIKey.iconStyle, iconStyle.rawValue); enforceVisibilityRule() } }
    @Published public var showPercentage: Bool { didSet { save(UIKey.showPercentage, showPercentage); enforceVisibilityRule() } }
    @Published public var lpmTint: Bool { didSet { save(UIKey.lpmTint, lpmTint) } }
    @Published public var items: [MenuBarItem] { didSet { normaliseItems() } }
    @Published public var spacing: Int { didSet { clamp(\.spacing, UIDefaults.spacingRange, key: UIKey.spacing) } }
    @Published public var updateInterval: Int { didSet { clamp(\.updateInterval, UIDefaults.updateIntervalRange, key: UIKey.updateInterval) } }
    @Published public var rightClick: RightClickAction { didSet { save(UIKey.rightClick, rightClick.rawValue) } }
    @Published public var popoverLayout: [PopoverWidget] { didSet { normaliseLayout() } }
    @Published public var popoverShowPercentage: Bool { didSet { save(UIKey.popoverShowPercentage, popoverShowPercentage) } }
    @Published public var showOnStartup: Bool { didSet { save(UIKey.showOnStartup, showOnStartup); enforceVisibilityRule() } }
    @Published public var showDockIcon: Bool { didSet { save(UIKey.showDockIcon, showDockIcon); enforceVisibilityRule() } }

    public init(defaults: UISettingsStorage = UserDefaults.standard) {
        self.defaults = defaults
        iconStyle = (defaults.object(forKey: UIKey.iconStyle) as? String).flatMap(MenuBarIconStyle.init(rawValue:)) ?? UIDefaults.iconStyle
        showPercentage = defaults.object(forKey: UIKey.showPercentage) as? Bool ?? UIDefaults.showPercentage
        lpmTint = defaults.object(forKey: UIKey.lpmTint) as? Bool ?? UIDefaults.lpmTint
        items = Self.parseItems(defaults.object(forKey: UIKey.items) as? [String])
        spacing = Self.clamped(defaults.object(forKey: UIKey.spacing) as? Int, UIDefaults.spacingRange, UIDefaults.spacing)
        updateInterval = Self.clamped(defaults.object(forKey: UIKey.updateInterval) as? Int, UIDefaults.updateIntervalRange, UIDefaults.updateInterval)
        rightClick = (defaults.object(forKey: UIKey.rightClick) as? String).flatMap(RightClickAction.init(rawValue:)) ?? UIDefaults.rightClick
        popoverLayout = (defaults.object(forKey: UIKey.popoverLayout) as? [String]).map(PopoverWidget.parseLayout) ?? UIDefaults.popoverLayout
        popoverShowPercentage = defaults.object(forKey: UIKey.popoverShowPercentage) as? Bool ?? UIDefaults.popoverShowPercentage
        showOnStartup = defaults.object(forKey: UIKey.showOnStartup) as? Bool ?? UIDefaults.showOnStartup
        showDockIcon = defaults.object(forKey: UIKey.showDockIcon) as? Bool ?? UIDefaults.showDockIcon
        // Observers don't run during init, so persist the forced values explicitly.
        if isVisibilityForced {
            showDockIcon = true; showOnStartup = true
            save(UIKey.showDockIcon, true); save(UIKey.showOnStartup, true)
        }
    }

    // MARK: Rules

    /// PID F22: with no icon and no percentage the menu bar gives no way to open the app, so the Dock icon
    /// and "Show on startup" are forced on.
    public var isVisibilityForced: Bool { iconStyle == .none && !showPercentage }

    public var effectiveShowDockIcon: Bool { showDockIcon || isVisibilityForced }
    public var effectiveShowOnStartup: Bool { showOnStartup || isVisibilityForced }

    private func enforceVisibilityRule() {
        guard isVisibilityForced else { return }
        if !showDockIcon { showDockIcon = true }
        if !showOnStartup { showOnStartup = true }
    }

    // MARK: Menu bar items

    public func toggleItem(_ item: MenuBarItem) {
        if let i = items.firstIndex(of: item) { items.remove(at: i) } else { items.append(item) }
    }

    /// "Reset" (PID F22): menu bar settings back to defaults.
    public func resetMenuBar() {
        iconStyle = UIDefaults.iconStyle
        showPercentage = UIDefaults.showPercentage
        lpmTint = UIDefaults.lpmTint
        items = UIDefaults.items
        spacing = UIDefaults.spacing
        updateInterval = UIDefaults.updateInterval
        rightClick = UIDefaults.rightClick
    }

    /// "Clear All" (PID F22): removes every menu bar item.
    public func clearMenuBarItems() { items = [] }

    // MARK: Popover layout

    public func applyPreset(_ preset: PopoverPreset) { popoverLayout = preset.widgets }

    public func addWidget(_ kind: PopoverWidgetKind) {
        guard !popoverLayout.contains(where: { $0.kind == kind }) else { return }
        popoverLayout.append(PopoverWidget(kind))
    }

    public func removeWidget(_ kind: PopoverWidgetKind) { popoverLayout.removeAll { $0.kind == kind } }

    public func moveWidget(_ kind: PopoverWidgetKind, by offset: Int) {
        guard let i = popoverLayout.firstIndex(where: { $0.kind == kind }) else { return }
        let j = min(max(i + offset, 0), popoverLayout.count - 1)
        guard i != j else { return }
        var l = popoverLayout
        l.insert(l.remove(at: i), at: j)
        popoverLayout = l
    }

    public func moveWidgets(fromOffsets source: IndexSet, toOffset destination: Int) {
        var l = popoverLayout
        let moving = source.sorted().map { l[$0] }
        for i in source.sorted(by: >) { l.remove(at: i) }
        let insertAt = destination - source.filter { $0 < destination }.count
        l.insert(contentsOf: moving, at: min(max(insertAt, 0), l.count))
        popoverLayout = l
    }

    public func updateWidget(_ widget: PopoverWidget) {
        guard let i = popoverLayout.firstIndex(where: { $0.kind == widget.kind }) else { return }
        popoverLayout[i] = widget
    }

    public func widget(_ kind: PopoverWidgetKind) -> PopoverWidget? { popoverLayout.first { $0.kind == kind } }

    // MARK: Persistence helpers

    private func save(_ key: String, _ value: Any) { defaults.set(value, forKey: key) }

    private func clamp(_ kp: ReferenceWritableKeyPath<UISettings, Int>, _ range: ClosedRange<Int>, key: String) {
        let v = self[keyPath: kp]
        let c = min(max(v, range.lowerBound), range.upperBound)
        if c != v { self[keyPath: kp] = c; return }
        save(key, c)
    }

    private func normaliseItems() {
        var seen = Set<MenuBarItem>()
        let unique = items.filter { seen.insert($0).inserted }
        if unique != items { items = unique; return }
        save(UIKey.items, items.map(\.rawValue))
    }

    private func normaliseLayout() {
        var seen = Set<PopoverWidgetKind>()
        let unique = popoverLayout.filter { $0.kind.isUserPlaceable && seen.insert($0.kind).inserted }
        if unique != popoverLayout { popoverLayout = unique; return }
        save(UIKey.popoverLayout, popoverLayout.map(\.serialized))
    }

    static func parseItems(_ raw: [String]?) -> [MenuBarItem] {
        var seen = Set<MenuBarItem>()
        return (raw ?? []).compactMap(MenuBarItem.init(rawValue:)).filter { seen.insert($0).inserted }
    }

    static func clamped(_ v: Int?, _ range: ClosedRange<Int>, _ fallback: Int) -> Int {
        guard let v else { return fallback }
        return min(max(v, range.lowerBound), range.upperBound)
    }
}
