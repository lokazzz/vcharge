import Foundation
import VibeChargeCore

/// Which charge-control SMC keys a Mac exposes, and the byte values to write to them.
///
/// Values come from the sourced table in `docs/spike/REPORT.md` (reference: `actuallymentor/battery`, MIT,
/// values only). None of the writes has been verified on the reference machine yet (spike E2/E3).
public struct SMCKeyProfile: Sendable, Equatable {
    /// How charging is inhibited (stop charging while the adapter keeps powering the Mac).
    public enum InhibitMethod: String, Sendable, Equatable {
        /// `CHTE` = 01000000 / 00000000 (macOS 26 "Tahoe" firmware). Absent on macOS 27 (spike S1).
        case chte
        /// `CH0B` and `CH0C` = 02 / 00 (legacy Apple silicon firmware). Both keys must exist.
        case ch0bc
    }

    /// How the adapter is disabled (run from the battery while plugged in).
    public enum AdapterMethod: String, Sendable, Equatable {
        /// `CHIE` = 08 / 00. Preferred by the reference when present; present on the reference machine.
        case chie
        /// `CH0J` = 01 / 00 (needs root to read on the reference machine).
        case ch0j
        /// `CH0I` = 01 / 00 (older firmware, Intel).
        case ch0i
    }

    public var inhibit: InhibitMethod?
    public var adapter: AdapterMethod?
    /// `ACLC` (MagSafe LED) exists.
    public var led: Bool
    /// `BCLM` (Intel persistent charge limit) exists.
    public var bclm: Bool
    /// `CH0I` exists (the Intel backend's adapter-disable key, independent of the preferred `adapter` method).
    public var ch0i: Bool

    public init(inhibit: InhibitMethod? = nil, adapter: AdapterMethod? = nil, led: Bool = false, bclm: Bool = false, ch0i: Bool? = nil) {
        self.inhibit = inhibit; self.adapter = adapter; self.led = led; self.bclm = bclm
        self.ch0i = ch0i ?? (adapter == .ch0i)
    }

    /// Probes key existence (read-only). Preference order: `CHTE` over `CH0B`+`CH0C`; `CHIE` over `CH0J` over `CH0I`.
    public static func probe(_ exists: (SMCKey) -> Bool) -> SMCKeyProfile {
        var p = SMCKeyProfile()
        if exists(Keys.chte) { p.inhibit = .chte }
        else if exists(Keys.ch0b) && exists(Keys.ch0c) { p.inhibit = .ch0bc }
        if exists(Keys.chie) { p.adapter = .chie }
        else if exists(Keys.ch0j) { p.adapter = .ch0j }
        else if exists(Keys.ch0i) { p.adapter = .ch0i }
        p.led = exists(Keys.aclc)
        p.bclm = exists(Keys.bclm)
        p.ch0i = exists(Keys.ch0i)
        return p
    }

    public static func probe(_ smc: any SMCAccess) -> SMCKeyProfile { probe { smc.exists($0) } }

    /// Capabilities the SMC charge backend could enforce with these keys (BCLM is handled by `IntelBCLMBackend`).
    public var smcCapabilities: ControlCapability {
        var c: ControlCapability = []
        if inhibit != nil { c.insert(.chargeInhibit) }
        if adapter != nil { c.insert(.adapterDisable) }
        if led { c.insert(.led) }
        return c
    }

    // MARK: Key table

    public enum Keys {
        public static let chte: SMCKey = "CHTE"
        public static let ch0b: SMCKey = "CH0B"
        public static let ch0c: SMCKey = "CH0C"
        public static let chie: SMCKey = "CHIE"
        public static let ch0j: SMCKey = "CH0J"
        public static let ch0i: SMCKey = "CH0I"
        public static let aclc: SMCKey = "ACLC"
        public static let bclm: SMCKey = "BCLM"
    }

    /// Writes that turn the inhibit on or off, in order.
    public static func inhibitWrites(_ method: InhibitMethod, on: Bool) -> [SMCWriteStep] {
        switch method {
        case .chte: [SMCWriteStep(Keys.chte, on ? [0x01, 0x00, 0x00, 0x00] : [0x00, 0x00, 0x00, 0x00])]
        case .ch0bc: [SMCWriteStep(Keys.ch0b, [on ? 0x02 : 0x00]), SMCWriteStep(Keys.ch0c, [on ? 0x02 : 0x00])]
        }
    }

    /// Writes that disable (`disabled == true`) or re-enable the adapter.
    public static func adapterWrites(_ method: AdapterMethod, disabled: Bool) -> [SMCWriteStep] {
        switch method {
        case .chie: [SMCWriteStep(Keys.chie, [disabled ? 0x08 : 0x00])]
        case .ch0j: [SMCWriteStep(Keys.ch0j, [disabled ? 0x01 : 0x00])]
        case .ch0i: [SMCWriteStep(Keys.ch0i, [disabled ? 0x01 : 0x00])]
        }
    }

    /// `ACLC` byte for an LED colour.
    ///
    /// - `system` → `00` (hand the LED back to macOS; the reference marks this value "a guess").
    /// - `green` → `03`, `orange` → `04`.
    /// - `off` → `01`: inferred. The sourced table only says the reference sets `01` during discharge; that it
    ///   means "LED off" is our reading, unverified until spike E3.
    /// - `orangeBlink` → `04` (orange). A blink would need ~1 Hz SMC writes alternating with a value whose
    ///   meaning is unverified (`00` is "system", not "off"), so it is mapped to steady orange until spike E3
    ///   confirms the LED behaviour.
    public static func ledByte(_ color: LEDColor) -> UInt8 {
        switch color {
        case .system: 0x00
        case .green: 0x03
        case .orange, .orangeBlink: 0x04
        case .off: 0x01
        }
    }
}

/// One SMC write: key plus the exact bytes (length must match the key's size).
public struct SMCWriteStep: Sendable, Equatable, CustomStringConvertible {
    public let key: SMCKey
    public let bytes: [UInt8]
    public init(_ key: SMCKey, _ bytes: [UInt8]) { self.key = key; self.bytes = bytes }
    public var description: String { "\(key.name)=\(bytes.map { String(format: "%02x", $0) }.joined())" }
}

public enum SMCBackendError: Error, Equatable, CustomStringConvertible {
    case readBackMismatch(key: String, expected: [UInt8], actual: [UInt8])
    case restoreFailed([String])

    public var description: String {
        func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
        return switch self {
        case .readBackMismatch(let k, let e, let a): "SMC \(k) read back \(hex(a)) after writing \(hex(e))"
        case .restoreFailed(let errors): "restoring defaults failed: \(errors.joined(separator: "; "))"
        }
    }
}

/// Shared write helper: compare with the current value, write only on change, then read back and verify.
enum SMCWriter {
    /// Returns true when a write happened.
    @discardableResult
    static func ensure(_ step: SMCWriteStep, on smc: any SMCAccess, force: Bool = false) throws -> Bool {
        if !force, let current = try? smc.read(step.key), Array(current.bytes.prefix(step.bytes.count)) == step.bytes {
            return false
        }
        try smc.write(step.key, bytes: step.bytes)
        let back = try smc.read(step.key)
        let actual = Array(back.bytes.prefix(step.bytes.count))
        guard actual == step.bytes else {
            throw SMCBackendError.readBackMismatch(key: step.key.name, expected: step.bytes, actual: actual)
        }
        return true
    }
}

/// Battery temperature from the SMC (`TB0T`, little-endian `flt`, °C), spike S7.
public enum SMCTemperature {
    public static func batteryCelsius(_ smc: any SMCAccess) -> Double? {
        guard let v = try? smc.read("TB0T"), v.type == "flt ", v.bytes.count >= 4 else { return nil }
        let bits = v.bytes.prefix(4).enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << (8 * UInt32($1.offset))) }
        let celsius = Double(Float(bitPattern: bits))
        guard celsius > -20 && celsius < 100 else { return nil }
        return (celsius * 10).rounded() / 10
    }
}
