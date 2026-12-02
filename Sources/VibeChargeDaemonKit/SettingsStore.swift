import Foundation
import VibeChargeCore

public protocol SettingsStore: Sendable {
    /// nil when nothing has been saved yet (first run).
    func loadIfPresent() -> Settings?
    func save(_ settings: Settings) throws
}

public extension SettingsStore {
    func load() -> Settings { loadIfPresent() ?? Settings() }
}

/// JSON file store. Default location is system-wide because the daemon owns the settings (PID §7.1).
public struct FileSettingsStore: SettingsStore {
    public static let defaultURL = URL(fileURLWithPath: "/Library/Application Support/VibeCharge/config.json")
    public let url: URL

    public init(url: URL = FileSettingsStore.defaultURL) { self.url = url }

    public func loadIfPresent() -> Settings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? VChargeJSON.decoder().decode(Settings.self, from: data)) ?? Settings()
    }

    public func save(_ settings: Settings) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try VChargeJSON.encoder(pretty: true).encode(settings).write(to: url, options: .atomic)
    }
}

public final class MemorySettingsStore: SettingsStore, @unchecked Sendable { // guarded by lock
    private let lock = NSLock()
    private var settings: Settings?
    public init(_ settings: Settings? = Settings()) { self.settings = settings }
    public func loadIfPresent() -> Settings? { lock.withLock { settings } }
    public func save(_ s: Settings) throws { lock.withLock { settings = s } }
}
