import Foundation
import IOKit
import IOKit.pwr_mgt
import VibeChargeCore

/// A scheduled power event as listed by `IOPMCopyScheduledPowerEvents`.
public struct ScheduledPowerEvent: Sendable, Equatable {
    public var date: Date
    public var scheduledBy: String
    public var type: String
    public init(date: Date, scheduledBy: String, type: String) { self.date = date; self.scheduledBy = scheduledBy; self.type = type }
}

/// The IOPM calls, injectable so the mapping is tested without scheduling anything.
public struct PowerEventSchedulingAPI: Sendable {
    public var schedule: @Sendable (_ date: Date, _ scheduledBy: String, _ type: String) -> IOReturn
    public var cancel: @Sendable (_ date: Date, _ scheduledBy: String, _ type: String) -> IOReturn
    public var list: @Sendable () -> [ScheduledPowerEvent]

    public init(schedule: @escaping @Sendable (Date, String, String) -> IOReturn,
                cancel: @escaping @Sendable (Date, String, String) -> IOReturn,
                list: @escaping @Sendable () -> [ScheduledPowerEvent]) {
        self.schedule = schedule; self.cancel = cancel; self.list = list
    }

    /// Real IOKit. Scheduling and cancelling require root.
    public static let live = PowerEventSchedulingAPI(
        schedule: { date, by, type in IOPMSchedulePowerEvent(date as CFDate, by as CFString, type as CFString) },
        cancel: { date, by, type in IOPMCancelScheduledPowerEvent(date as CFDate, by as CFString, type as CFString) },
        list: {
            guard let raw = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] else { return [] }
            return IOKitWakeScheduler.parse(raw)
        })
}

public enum WakeSchedulingError: Error, Equatable, CustomStringConvertible {
    case ioReturn(operation: String, code: Int32)
    public var description: String {
        switch self {
        case .ioReturn(let op, let code): "\(op) failed (IOReturn 0x\(String(UInt32(bitPattern: code), radix: 16))); root is required"
        }
    }
}

/// Wake timers for schedule tasks (F08, sponsor decision D4) through `IOPMSchedulePowerEvent(kIOPMAutoWake)`.
///
/// Each task id maps to its own `scheduledBy` tag (`tagPrefix` + id), so our events can be found and cancelled
/// without touching anyone else's (`pmset -g sched` shows the tag). Requires root.
public struct IOKitWakeScheduler: WakeScheduling {
    public static let tagPrefix = "vibecharge.wake."
    public static let wakeType = "wake" // kIOPMAutoWake

    private let api: PowerEventSchedulingAPI

    public init(api: PowerEventSchedulingAPI = .live) { self.api = api }

    public static func tag(for id: String) -> String { tagPrefix + id }

    /// Task id for one of our tags; nil for foreign events.
    public static func id(fromTag tag: String) -> String? {
        tag.hasPrefix(tagPrefix) ? String(tag.dropFirst(tagPrefix.count)) : nil
    }

    /// Our wake events, optionally for one id.
    public static func ours(_ events: [ScheduledPowerEvent], id: String? = nil) -> [ScheduledPowerEvent] {
        events.filter { e in
            guard e.type == wakeType, let eid = Self.id(fromTag: e.scheduledBy) else { return false }
            return id.map { $0 == eid } ?? true
        }
    }

    public static func parse(_ raw: [[String: Any]]) -> [ScheduledPowerEvent] {
        raw.compactMap { d in
            guard let date = d["time"] as? Date, let by = d["scheduledby"] as? String, let type = d["eventtype"] as? String else { return nil }
            return ScheduledPowerEvent(date: date, scheduledBy: by, type: type)
        }
    }

    /// Wake events we registered (for `vcharge schedule list`).
    public func scheduledWakes() -> [(id: String, date: Date)] {
        Self.ours(api.list()).compactMap { e in Self.id(fromTag: e.scheduledBy).map { ($0, e.date) } }
    }

    public func scheduleWake(id: String, at date: Date) async throws {
        let existing = Self.ours(api.list(), id: id)
        // IOPM stores whole seconds; treat an existing event within 1 s as the same one.
        if existing.count == 1, abs(existing[0].date.timeIntervalSince(date)) < 1 { return }
        try cancel(existing)
        let r = api.schedule(date, Self.tag(for: id), Self.wakeType)
        guard r == kIOReturnSuccess else { throw WakeSchedulingError.ioReturn(operation: "IOPMSchedulePowerEvent", code: r) }
    }

    public func cancelWake(id: String) async throws {
        try cancel(Self.ours(api.list(), id: id))
    }

    public func cancelAll() async throws {
        try cancel(Self.ours(api.list()))
    }

    /// Cancels every event (arguments must match the originals exactly), then reports the first failure.
    private func cancel(_ events: [ScheduledPowerEvent]) throws {
        var failure: Int32?
        for e in events {
            let r = api.cancel(e.date, e.scheduledBy, e.type)
            if r != kIOReturnSuccess && failure == nil { failure = r }
        }
        if let failure { throw WakeSchedulingError.ioReturn(operation: "IOPMCancelScheduledPowerEvent", code: failure) }
    }
}
