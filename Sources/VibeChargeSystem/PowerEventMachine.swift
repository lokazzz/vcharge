import Foundation
import VibeChargeCore

/// Pure state machine behind `IOKitPowerEvents`: fed with IOKit message codes, it decides which events to
/// emit and when to allow a power change. No IOKit, so every path is unit-tested.
///
/// Rules:
/// - `CanSystemSleep` (idle sleep query) → allow immediately (VibeCharge never vetoes sleep).
/// - `SystemWillSleep` → emit `.willSleep`, hold the notification until `acknowledge` or the timeout fires,
///   whichever comes first; `IOAllowPowerChange` is issued exactly once per notification, so sleep is
///   never blocked indefinitely (macOS itself waits at most ~30 s).
/// - `SystemHasPoweredOn` → emit `.didWake` (a still-pending sleep notification is allowed first).
/// - Clamshell: the first observed state is recorded silently; later changes emit `.lidClosed`/`.lidOpened`.
public struct PowerEventMachine: Sendable, Equatable {
    public enum Message {
        // iokit_common_msg(x) = sys_iokit (0xE0000000) | sub_iokit_common (0) | x  (IOMessage.h)
        public static let canSystemSleep: UInt32 = 0xE000_0270
        public static let systemWillSleep: UInt32 = 0xE000_0280
        public static let systemWillNotSleep: UInt32 = 0xE000_0290
        public static let systemHasPoweredOn: UInt32 = 0xE000_0300
        public static let systemWillPowerOn: UInt32 = 0xE000_0320
        // iokit_family_msg(sub_iokit_powermanagement = err_sub(13), 0x100)  (IOPM.h)
        public static let clamshellStateChange: UInt32 = 0xE003_4100
        /// Bit 0 of the clamshell message argument: lid closed (`kClamshellStateBit`).
        public static let clamshellStateBit = 1 << 0
    }

    public enum Input: Sendable, Equatable {
        /// A message from `IORegisterForSystemPower`; `argument` is the notification id for sleep messages.
        case systemPower(UInt32, argument: Int)
        /// A general-interest message from IOPMrootDomain.
        case rootDomainInterest(UInt32, argument: Int)
        case acknowledge
        case ackTimeout(token: Int)
        /// Polled `AppleClamshellState`.
        case clamshell(closed: Bool)
    }

    public enum Effect: Sendable, Equatable {
        case emit(SystemPowerEvent)
        case allowPowerChange(notificationID: Int)
        case scheduleAckTimeout(token: Int, seconds: Double)
    }

    public var ackTimeout: Double
    public private(set) var pendingSleep: (id: Int, token: Int)?
    public private(set) var lidClosed: Bool?
    private var nextToken = 0

    public init(ackTimeout: Double = 2) { self.ackTimeout = ackTimeout }

    public static func == (a: Self, b: Self) -> Bool {
        a.ackTimeout == b.ackTimeout && a.pendingSleep?.id == b.pendingSleep?.id && a.pendingSleep?.token == b.pendingSleep?.token
            && a.lidClosed == b.lidClosed && a.nextToken == b.nextToken
    }

    public mutating func handle(_ input: Input) -> [Effect] {
        switch input {
        case .systemPower(let msg, let arg):
            switch msg {
            case Message.canSystemSleep:
                return [.allowPowerChange(notificationID: arg)]
            case Message.systemWillSleep:
                var effects = releasePending()
                nextToken += 1
                pendingSleep = (arg, nextToken)
                effects += [.emit(.willSleep), .scheduleAckTimeout(token: nextToken, seconds: ackTimeout)]
                return effects
            case Message.systemHasPoweredOn:
                return releasePending() + [.emit(.didWake)]
            default:
                return [] // WillNotSleep, WillPowerOn: nothing to do
            }
        case .rootDomainInterest(let msg, let arg):
            guard msg == Message.clamshellStateChange else { return [] }
            return lid(closed: arg & Message.clamshellStateBit != 0)
        case .acknowledge:
            return releasePending()
        case .ackTimeout(let token):
            guard pendingSleep?.token == token else { return [] }
            return releasePending()
        case .clamshell(let closed):
            return lid(closed: closed)
        }
    }

    private mutating func releasePending() -> [Effect] {
        guard let p = pendingSleep else { return [] }
        pendingSleep = nil
        return [.allowPowerChange(notificationID: p.id)]
    }

    private mutating func lid(closed: Bool) -> [Effect] {
        defer { lidClosed = closed }
        guard let previous = lidClosed, previous != closed else { return [] }
        return [.emit(closed ? .lidClosed : .lidOpened)]
    }
}
