import Foundation
import UserNotifications

/// Posts user notifications. Injected so tests and unbundled runs never touch `UNUserNotificationCenter`.
@MainActor
public protocol UserNotifying: AnyObject {
    func requestAuthorization()
    func post(_ notice: UserNotice)
}

/// Does nothing; records notices for tests.
@MainActor
public final class RecordingNotifier: UserNotifying {
    public private(set) var posted: [UserNotice] = []
    public init() {}
    public func requestAuthorization() {}
    public func post(_ notice: UserNotice) { posted.append(notice) }
}

/// `UNUserNotificationCenter` wrapper. `UNUserNotificationCenter.current()` raises when the process is not
/// running from an app bundle (e.g. `swift run`, `swift test`), so every call is gated on `isAvailable`.
@MainActor
public final class SystemNotifier: UserNotifying {
    public static var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    public init() {}

    public func requestAuthorization() {
        guard Self.isAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public func post(_ notice: UserNotice) {
        guard Self.isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        let request = UNNotificationRequest(identifier: "vibecharge.\(notice.kind.rawValue)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}
