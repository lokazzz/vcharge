import AppKit
import Combine
import SwiftUI

/// Process-wide wiring for the menu bar app: model, window routing, Dock icon policy, startup window
/// and the menu bar right-click action. Lives in the library so the executable stays a thin `App`.
@MainActor
public final class AppController: ObservableObject {
    public let model: AppModel
    public let router: WindowRouter
    public let registration: DaemonRegistrationModel
    /// Bound to `MenuBarExtra(isInserted:)`: hidden only when the label would be empty.
    @Published public var menuBarInserted = true

    private var cancellables: Set<AnyCancellable> = []
    private var rightClickMonitor: Any?
    private var dashboardWindow: NSWindow?
    /// Set by a SwiftUI view once scenes exist; used to open the `Window` scene.
    public var openWindowAction: ((String) -> Void)?

    public static let dashboardWindowID = "dashboard"

    public init(model: AppModel, registration: DaemonRegistration = .live()) {
        self.model = model
        self.registration = DaemonRegistrationModel(registration: registration)
        self.router = WindowRouter()
        router.openDashboard = { [weak self] in self?.openDashboard() }
        router.openSettings = { Self.openSettings() }
        router.quit = { NSApp.terminate(nil) }

        model.settings.objectWillChange
            .merge(with: model.objectWillChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyPresentation() }
            .store(in: &cancellables)
    }

    /// Builds the controller for the running app using the CLI's client selection (`DaemonConnection`).
    public static func live() -> AppController {
        let model = AppModel(client: DaemonConnection.makeClient(), settings: UISettings(), session: SessionHelper())
        return AppController(model: model)
    }

    /// Call once from `applicationDidFinishLaunching`.
    public func launched() {
        // Register the embedded LaunchDaemon unless a .pkg installed it (or it is already registered).
        // The simulated daemon needs no service.
        if DaemonConnection.mode() == .privileged { registration.registerIfNeeded() }
        applyPresentation()
        installRightClickMonitor()
        model.start()
        if model.settings.effectiveShowOnStartup { openDashboard() }
    }

    /// Dock click with no visible windows.
    public func reopen() { openDashboard() }

    // MARK: Presentation

    private func applyPresentation() {
        let settings = model.settings
        let policy: NSApplication.ActivationPolicy = settings.effectiveShowDockIcon ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
        let inserted = !model.menuBarLabel.isEmpty
        if inserted != menuBarInserted { menuBarInserted = inserted }
    }

    public func openDashboard() {
        NSApp.activate(ignoringOtherApps: true)
        if let open = openWindowAction {
            open(Self.dashboardWindowID)
            return
        }
        // Fallback before any SwiftUI view captured `openWindow` (e.g. startup with a hidden menu bar item).
        if dashboardWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: DashboardView(model: model)))
            window.title = "VibeCharge Dashboard"
            window.setContentSize(NSSize(width: 620, height: 680))
            window.isReleasedWhenClosed = false
            dashboardWindow = window
        }
        dashboardWindow?.makeKeyAndOrderFront(nil)
    }

    public static func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        // macOS 13 selector; macOS 14+ also provides SettingsLink/openSettings for views.
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    // MARK: Right-click (PID F22)

    /// `MenuBarExtra` has no right-click API. A local event monitor sees right clicks on our own status item
    /// window (`NSStatusBarWindow`) and runs the configured action; with "Nothing" the event passes through.
    private func installRightClickMonitor() {
        guard rightClickMonitor == nil else { return }
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseUp]) { [weak self] event in
            guard let self, let window = event.window,
                  String(describing: type(of: window)).contains("StatusBarWindow") else { return event }
            return self.handleRightClick(event) ? nil : event
        }
    }

    /// Returns true when the event was consumed.
    @discardableResult
    public func handleRightClick(_ event: NSEvent?) -> Bool {
        switch model.settings.rightClick {
        case .nothing:
            return false
        case .toggleCharging:
            Task { await model.toggleCharging() }
        case .toggleLPM:
            Task { await model.toggleLowPowerMode() }
        case .openDashboard:
            openDashboard()
        case .likeLeftClick:
            guard let button = event?.window?.contentView?.hitTest(event?.locationInWindow ?? .zero) as? NSButton
                    ?? event?.window?.contentView?.subviews.compactMap({ $0 as? NSButton }).first else { return false }
            button.performClick(nil)
        }
        return true
    }
}

/// Captures SwiftUI's `openWindow` so AppKit code can open the Dashboard `Window` scene.
public struct OpenWindowCapture: ViewModifier {
    let controller: AppController
    @Environment(\.openWindow) private var openWindow

    public init(controller: AppController) { self.controller = controller }

    public func body(content: Content) -> some View {
        content.onAppear {
            let open = openWindow
            controller.openWindowAction = { id in open(id: id) }
        }
    }
}
