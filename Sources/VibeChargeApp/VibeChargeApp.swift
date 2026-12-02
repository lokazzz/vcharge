import AppKit
import SwiftUI
import VibeChargeUI

/// Entry point. `--unregister-daemon` unregisters the embedded LaunchDaemon (SMAppService) and exits
/// without any UI; the uninstaller runs it with a timeout. Otherwise the menu bar app starts.
@main
enum Entry {
    static func main() {
        if CommandLine.arguments.contains("--unregister-daemon") {
            let code = DaemonRegistration.live().unregisterBlocking(timeout: 12) { line in
                FileHandle.standardError.write(Data("VibeChargeApp: \(line)\n".utf8))
            }
            exit(code)
        }
        VibeChargeApp.main()
    }
}

/// VibeCharge menu bar app. A thin client of the daemon (PID §7.1); the client is chosen like the CLI:
/// `VCHARGE_SIMULATED=1` (in-process simulated daemon), `VCHARGE_XPC_USER=1` (per-user agent), or the
/// privileged system daemon by default.
struct VibeChargeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var controller = AppDelegate.controller

    var body: some Scene {
        MenuBarExtra(isInserted: $controller.menuBarInserted) {
            PopoverView(model: controller.model, router: controller.router)
                .modifier(OpenWindowCapture(controller: controller))
        } label: {
            MenuBarLabel(model: controller.model)
                .modifier(OpenWindowCapture(controller: controller))
        }
        .menuBarExtraStyle(.window)

        Window("VibeCharge Dashboard", id: AppController.dashboardWindowID) {
            DashboardView(model: controller.model)
                .modifier(OpenWindowCapture(controller: controller))
        }
        .defaultSize(width: 620, height: 680)

        Settings {
            SettingsView(model: controller.model, registration: controller.registration)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let controller = AppController.live()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.controller.launched()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { Self.controller.reopen() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.controller.model.stop()
    }
}
