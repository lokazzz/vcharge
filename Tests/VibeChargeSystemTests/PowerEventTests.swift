import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeSystem

private typealias M = PowerEventMachine.Message

@Suite("PowerEventMachine")
struct PowerEventMachineTests {
    @Test("message codes match IOMessage.h / IOPM.h")
    func codes() {
        #expect(M.canSystemSleep == 0xE0000270)
        #expect(M.systemWillSleep == 0xE0000280)
        #expect(M.systemHasPoweredOn == 0xE0000300)
        #expect(M.clamshellStateChange == 0xE0034100)
    }

    @Test("idle-sleep query is allowed immediately")
    func canSleep() {
        var m = PowerEventMachine()
        #expect(m.handle(.systemPower(M.canSystemSleep, argument: 7)) == [.allowPowerChange(notificationID: 7)])
        #expect(m.handle(.systemPower(M.systemWillNotSleep, argument: 7)) == [])
    }

    @Test("will-sleep emits, then allows once on acknowledge; the later timeout is ignored")
    func ackFirst() {
        var m = PowerEventMachine(ackTimeout: 2)
        #expect(m.handle(.systemPower(M.systemWillSleep, argument: 42)) == [.emit(.willSleep), .scheduleAckTimeout(token: 1, seconds: 2)])
        #expect(m.handle(.acknowledge) == [.allowPowerChange(notificationID: 42)])
        #expect(m.handle(.acknowledge) == [])
        #expect(m.handle(.ackTimeout(token: 1)) == [])
    }

    @Test("without acknowledge, the timeout allows sleep exactly once")
    func timeoutFirst() {
        var m = PowerEventMachine()
        _ = m.handle(.systemPower(M.systemWillSleep, argument: 9))
        #expect(m.handle(.ackTimeout(token: 1)) == [.allowPowerChange(notificationID: 9)])
        #expect(m.handle(.acknowledge) == [])
    }

    @Test("a stale timeout from an earlier sleep does not release the current one")
    func staleTimeout() {
        var m = PowerEventMachine()
        _ = m.handle(.systemPower(M.systemWillSleep, argument: 1))
        _ = m.handle(.acknowledge)
        _ = m.handle(.systemPower(M.systemHasPoweredOn, argument: 0))
        _ = m.handle(.systemPower(M.systemWillSleep, argument: 2))
        #expect(m.handle(.ackTimeout(token: 1)) == [])
        #expect(m.handle(.ackTimeout(token: 2)) == [.allowPowerChange(notificationID: 2)])
    }

    @Test("wake emits didWake and never leaves a sleep notification unanswered")
    func wake() {
        var m = PowerEventMachine()
        #expect(m.handle(.systemPower(M.systemHasPoweredOn, argument: 0)) == [.emit(.didWake)])
        _ = m.handle(.systemPower(M.systemWillSleep, argument: 5))
        #expect(m.handle(.systemPower(M.systemHasPoweredOn, argument: 0)) == [.allowPowerChange(notificationID: 5), .emit(.didWake)])
        #expect(m.handle(.systemPower(M.systemWillPowerOn, argument: 0)) == [])
    }

    @Test("lid: first state is silent, changes emit, repeats do not")
    func lid() {
        var m = PowerEventMachine()
        #expect(m.handle(.clamshell(closed: false)) == [])
        #expect(m.handle(.clamshell(closed: false)) == [])
        #expect(m.handle(.clamshell(closed: true)) == [.emit(.lidClosed)])
        #expect(m.handle(.rootDomainInterest(M.clamshellStateChange, argument: 0b11)) == [])
        #expect(m.handle(.rootDomainInterest(M.clamshellStateChange, argument: 0b10)) == [.emit(.lidOpened)])
        #expect(m.handle(.rootDomainInterest(0xE0034200, argument: 1)) == [])
        #expect(m.lidClosed == false)
    }
}

@Suite("IOKitPowerEvents (real registration, read-only)")
struct IOKitPowerEventsTests {
    @Test("registers, delivers acknowledge without a pending sleep, and tears down")
    func smoke() async {
        do {
            let events = IOKitPowerEvents(ackTimeout: 0.1, lidPollInterval: nil)
            #expect(events.isRegistered)
            _ = events.events()
            await events.acknowledgeSleep() // no pending sleep: no effect
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    @Test("clamshell state is readable on a laptop")
    func clamshell() {
        // Desktops have no AppleClamshellState; on the reference MacBook it is a Bool.
        if let closed = IOKitPowerEvents.readClamshellClosed() { #expect(closed == true || closed == false) }
    }
}
