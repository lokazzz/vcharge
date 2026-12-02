import Foundation
@testable import VibeChargeCore
@testable import VibeChargeHardware

/// TEST-ONLY in-memory SMC. Models key sizes (a wrong-length write fails like the real SMC), unreadable keys,
/// keys that ignore writes (read-back mismatch) and write failures. Never touches hardware.
final class FakeSMC: SMCAccess, @unchecked Sendable { // state guarded by lock
    struct Entry { var type: String; var bytes: [UInt8] }
    private let lock = NSLock()
    private var entries: [String: Entry]
    private var _writes: [SMCWriteStep] = []
    var unreadable: Set<String> = []
    /// Writes are accepted but the value does not change.
    var stuck: Set<String> = []
    var failingWrites: Set<String> = []

    struct Failure: Error, Equatable { let key: String }

    init(_ entries: [String: Entry]) { self.entries = entries }

    var writes: [SMCWriteStep] { lock.withLock { _writes } }
    var writtenDescriptions: [String] { writes.map(\.description) }
    func value(_ key: String) -> [UInt8]? { lock.withLock { entries[key]?.bytes } }
    func set(_ key: String, _ bytes: [UInt8]) { lock.withLock { entries[key]?.bytes = bytes } }
    func clearWrites() { lock.withLock { _writes.removeAll() } }

    func read(_ key: SMCKey) throws -> SMCValue {
        try lock.withLock {
            guard let e = entries[key.name] else { throw SMCError.keyNotFound(key.name) }
            if unreadable.contains(key.name) { throw SMCError.smcResult(0x85) }
            return SMCValue(key: key, type: e.type, bytes: e.bytes)
        }
    }

    func write(_ key: SMCKey, bytes: [UInt8]) throws {
        try lock.withLock {
            guard let e = entries[key.name] else { throw SMCError.keyNotFound(key.name) }
            guard e.bytes.count == bytes.count else { throw SMCError.sizeMismatch(expected: e.bytes.count, got: bytes.count) }
            if failingWrites.contains(key.name) { throw Failure(key: key.name) }
            _writes.append(SMCWriteStep(key, bytes))
            if !stuck.contains(key.name) { entries[key.name]?.bytes = bytes }
        }
    }

    func exists(_ key: SMCKey) -> Bool { lock.withLock { entries[key.name] != nil } }

    // MARK: Key sets

    static let common: [String: Entry] = ["TB0T": Entry(type: "flt ", bytes: [0x00, 0x00, 0xF8, 0x41])] // 31.0 °C LE

    /// Reference machine (M4, macOS 27.0.1): CHIE + ACLC, no CHTE/CH0B/CH0C/CH0I.
    static func thisMac() -> FakeSMC {
        FakeSMC(common.merging(["CHIE": Entry(type: "hex_", bytes: [0x00]), "ACLC": Entry(type: "ui8 ", bytes: [0x03])]) { a, _ in a })
    }
    /// macOS 26 firmware: CHTE present.
    static func macOS26() -> FakeSMC {
        FakeSMC(common.merging(["CHTE": Entry(type: "ui32", bytes: [0, 0, 0, 0]), "CHIE": Entry(type: "hex_", bytes: [0x00]),
                                "ACLC": Entry(type: "ui8 ", bytes: [0x00])]) { a, _ in a })
    }
    /// Legacy Apple silicon firmware: CH0B + CH0C, CH0I.
    static func legacy() -> FakeSMC {
        FakeSMC(common.merging(["CH0B": Entry(type: "hex_", bytes: [0x00]), "CH0C": Entry(type: "hex_", bytes: [0x00]),
                                "CH0I": Entry(type: "hex_", bytes: [0x00]), "ACLC": Entry(type: "ui8 ", bytes: [0x00])]) { a, _ in a })
    }
    /// Intel: BCLM + CH0I.
    static func intel(bclm: UInt8 = 100, ch0i: Bool = true) -> FakeSMC {
        var e: [String: Entry] = ["BCLM": Entry(type: "ui8 ", bytes: [bclm])]
        if ch0i { e["CH0I"] = Entry(type: "hex_", bytes: [0x00]) }
        return FakeSMC(e)
    }
}

/// Builds a decision with only the outputs under test set.
func decision(_ state: ChargeState = .pause, inhibit: Bool = false, adapterOff: Bool = false, target: Int = 80,
              led: LEDColor = .system, preventSleep: Bool = false) -> PolicyDecision {
    PolicyDecision(state: state, chargingInhibited: inhibit, adapterDisabled: adapterOff, preventSleep: preventSleep,
                   targetLimit: target, led: led, events: [])
}

let sampleTelemetry = BatteryTelemetry(percent: 70, hardwarePercent: 69, isCharging: true, externalConnected: true,
                                       temperatureC: nil, voltageV: 12.5, currentA: 1.0, batteryPowerW: 12, cycleCount: 10,
                                       maxCapacityPercent: 95, adapter: nil, power: nil)
