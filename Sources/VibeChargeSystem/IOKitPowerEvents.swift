import Foundation
import IOKit
import IOKit.pwr_mgt
import VibeChargeCore

/// Sleep/wake and lid events from IOKit (PID S8, F11/F12).
///
/// - Sleep/wake: `IORegisterForSystemPower`, delivered on a private serial queue
///   (`IONotificationPortSetDispatchQueue`). `.willSleep` is emitted before the system sleeps; sleep is allowed
///   after `acknowledgeSleep()` or after `ackTimeout` seconds (default 2 s), whichever comes first.
/// - Lid: `AppleClamshellState` of IOPMrootDomain, from its general-interest notification
///   (`kIOPMMessageClamshellStateChange`) plus a slow poll as a fallback. Only changes are emitted.
/// - Display on/off: not emitted. `IODisplayWrangler` does not exist on Apple silicon (checked on the reference
///   machine), and the AppKit screen notifications are not available to a daemon.
///
/// All decisions are made by `PowerEventMachine`; this class only moves messages in and effects out.
public final class IOKitPowerEvents: SystemPowerEvents, @unchecked Sendable { // all state lives in `core`, confined to its queue
    private let core: Core

    /// - Parameters:
    ///   - ackTimeout: longest time sleep is held for `acknowledgeSleep()`.
    ///   - lidPollInterval: fallback poll of the clamshell state; nil disables polling.
    public init(ackTimeout: Double = 2, lidPollInterval: Double? = 5) {
        core = Core(machine: PowerEventMachine(ackTimeout: ackTimeout))
        core.start(lidPollInterval: lidPollInterval)
    }

    deinit { core.stop() }

    public func events() -> AsyncStream<SystemPowerEvent> { core.subscribe() }

    public func acknowledgeSleep() async { core.send(.acknowledge) }

    /// Whether the system-power registration succeeded.
    public var isRegistered: Bool { core.queue.sync { core.rootPort != 0 } }

    /// Current lid state from `AppleClamshellState` (nil on Macs without a lid).
    public static func readClamshellClosed() -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        let v = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? NSNumber)?.boolValue
    }

    // MARK: - Core (queue-confined)

    final class Core: @unchecked Sendable { // every mutable field is touched only on `queue`
        let queue = DispatchQueue(label: "vibecharge.power-events")
        private var machine: PowerEventMachine
        private var continuations: [UUID: AsyncStream<SystemPowerEvent>.Continuation] = [:]
        fileprivate var rootPort: io_connect_t = 0
        private var powerPort: IONotificationPortRef?
        private var powerNotifier: io_object_t = 0
        private var interestPort: IONotificationPortRef?
        private var interestNotifier: io_object_t = 0
        private var pollTimer: DispatchSourceTimer?
        private var selfRetain: Unmanaged<Core>?

        init(machine: PowerEventMachine) { self.machine = machine }

        func start(lidPollInterval: Double?) {
            queue.sync {
                let retained = Unmanaged.passRetained(self)
                selfRetain = retained
                let refcon = retained.toOpaque()

                rootPort = IORegisterForSystemPower(refcon, &powerPort, { refcon, _, type, arg in
                    guard let refcon else { return }
                    let core = Unmanaged<Core>.fromOpaque(refcon).takeUnretainedValue()
                    core.process(.systemPower(type, argument: Int(bitPattern: arg)))
                }, &powerNotifier)
                if let powerPort { IONotificationPortSetDispatchQueue(powerPort, queue) }

                let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
                if root != 0, let port = IONotificationPortCreate(kIOMainPortDefault) {
                    interestPort = port
                    IONotificationPortSetDispatchQueue(port, queue)
                    _ = IOServiceAddInterestNotification(port, root, "IOGeneralInterest", { refcon, _, type, arg in
                        guard let refcon else { return }
                        let core = Unmanaged<Core>.fromOpaque(refcon).takeUnretainedValue()
                        core.process(.rootDomainInterest(type, argument: Int(bitPattern: arg)))
                    }, refcon, &interestNotifier)
                }
                if root != 0 { IOObjectRelease(root) }

                if let closed = IOKitPowerEvents.readClamshellClosed() { process(.clamshell(closed: closed)) }
                if let interval = lidPollInterval {
                    let t = DispatchSource.makeTimerSource(queue: queue)
                    t.schedule(deadline: .now() + interval, repeating: interval)
                    t.setEventHandler { [unowned self] in
                        if let closed = IOKitPowerEvents.readClamshellClosed() { self.process(.clamshell(closed: closed)) }
                    }
                    t.resume()
                    pollTimer = t
                }
            }
        }

        /// Tears everything down on the queue; the self-retain keeps the core alive until then.
        func stop() {
            queue.async { [self] in
                pollTimer?.cancel(); pollTimer = nil
                // Never leave a sleep notification unanswered.
                if let p = machine.pendingSleep, rootPort != 0 { IOAllowPowerChange(rootPort, p.id) }
                if powerNotifier != 0 { IODeregisterForSystemPower(&powerNotifier); powerNotifier = 0 }
                if rootPort != 0 { IOServiceClose(rootPort); rootPort = 0 }
                if let powerPort { IONotificationPortDestroy(powerPort); self.powerPort = nil }
                if interestNotifier != 0 { IOObjectRelease(interestNotifier); interestNotifier = 0 }
                if let interestPort { IONotificationPortDestroy(interestPort); self.interestPort = nil }
                for c in continuations.values { c.finish() }
                continuations.removeAll()
                selfRetain?.release(); selfRetain = nil
            }
        }

        func subscribe() -> AsyncStream<SystemPowerEvent> {
            let (stream, continuation) = AsyncStream<SystemPowerEvent>.makeStream(bufferingPolicy: .bufferingNewest(32))
            let id = UUID()
            queue.async { self.continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let core = self else { return }
                core.queue.async { core.continuations[id] = nil }
            }
            return stream
        }

        func send(_ input: PowerEventMachine.Input) { queue.async { self.process(input) } }

        /// Must run on `queue`.
        private func process(_ input: PowerEventMachine.Input) {
            for effect in machine.handle(input) {
                switch effect {
                case .emit(let event):
                    for c in continuations.values { c.yield(event) }
                case .allowPowerChange(let id):
                    if rootPort != 0 { IOAllowPowerChange(rootPort, id) }
                case .scheduleAckTimeout(let token, let seconds):
                    queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.process(.ackTimeout(token: token)) }
                }
            }
        }
    }
}
