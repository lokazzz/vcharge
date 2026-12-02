import Foundation
import VibeChargeCore
import VibeChargeSchedule

/// Optional OS integrations the daemon uses when present (injected by vchargd; absent in tests and simulators
/// unless a test provides fakes). A missing service makes the matching request fail with exit 5.
public struct DaemonServices: Sendable {
    public var history: (any HistoryRecording)?
    public var energy: (any EnergyMonitoring)?
    public var powerModes: (any PowerModeControlling)?
    public var sleep: (any SleepAssertionControlling)?
    public var wake: (any WakeScheduling)?
    public var apiTokens: (any APITokenManaging)?
    /// Scheduled actions (F08). The daemon runs due tasks on every tick and keeps one wake timer for the next task.
    public var schedule: ScheduleEngine?

    public init(history: (any HistoryRecording)? = nil, energy: (any EnergyMonitoring)? = nil,
                powerModes: (any PowerModeControlling)? = nil, sleep: (any SleepAssertionControlling)? = nil,
                wake: (any WakeScheduling)? = nil, apiTokens: (any APITokenManaging)? = nil,
                schedule: ScheduleEngine? = nil) {
        self.history = history; self.energy = energy; self.powerModes = powerModes
        self.sleep = sleep; self.wake = wake; self.apiTokens = apiTokens
        self.schedule = schedule
    }

    public static let none = DaemonServices()
}
