import Foundation
import IOKit

/// Four-character SMC key, e.g. "CHTE".
public struct SMCKey: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let code: UInt32
    public let name: String

    public init(_ name: String) {
        precondition(name.utf8.count == 4, "SMC keys are exactly 4 ASCII characters")
        self.name = name
        self.code = name.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
    public init(stringLiteral value: String) { self.init(value) }
    public init(code: UInt32) {
        self.code = code
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        self.name = String(decoding: bytes, as: UTF8.self)
    }
    public var description: String { name }
}

public struct SMCValue: Sendable, Equatable {
    public let key: SMCKey
    /// Four-character data type, e.g. "ui8 ", "flt ", "hex_".
    public let type: String
    public let bytes: [UInt8]

    public init(key: SMCKey, type: String, bytes: [UInt8]) {
        self.key = key; self.type = type; self.bytes = bytes
    }
}

/// The SMC operations the backends need. `SMC` is the real implementation; tests use an in-memory fake,
/// so backend mapping logic can be verified without touching hardware.
public protocol SMCAccess: Sendable {
    func read(_ key: SMCKey) throws -> SMCValue
    /// Writes raw bytes. The real `SMC` additionally requires root and `SMCWriteGate.enable()`.
    func write(_ key: SMCKey, bytes: [UInt8]) throws
    /// Whether the key exists on this machine (read-only probe).
    func exists(_ key: SMCKey) -> Bool
}

public enum SMCError: Error, Equatable, CustomStringConvertible {
    case serviceNotFound
    case openFailed(kern_return_t)
    case callFailed(kern_return_t)
    case smcResult(UInt8)          // non-zero SMC result byte; 0x84 = key not found
    case keyNotFound(String)
    case writesDisabled
    case sizeMismatch(expected: Int, got: Int)

    public var description: String {
        switch self {
        case .serviceNotFound: "AppleSMC service not found"
        case .openFailed(let kr): "IOServiceOpen failed (\(kr))"
        case .callFailed(let kr): "IOConnectCallStructMethod failed (\(kr))"
        case .smcResult(let r): "SMC returned result 0x\(String(r, radix: 16))"
        case .keyNotFound(let k): "SMC key \(k) not found"
        case .writesDisabled: "SMC writes are disabled (SMCWriteGate)"
        case .sizeMismatch(let e, let g): "SMC value size mismatch (expected \(e), got \(g))"
        }
    }
}

/// Process-wide switch that must be explicitly opened before any SMC write is attempted.
/// The daemon opens it after start-up checks; tools and tests never do (PID §8, "no accidental writes").
public enum SMCWriteGate {
    nonisolated(unsafe) private static var _enabled = false   // set once at daemon start-up, before any concurrency
    private static let lock = NSLock()
    public static var isEnabled: Bool { lock.withLock { _enabled } }
    public static func enable() { lock.withLock { _enabled = true } }
    public static func disable() { lock.withLock { _enabled = false } }
}

/// Minimal client for the AppleSMC user client.
/// Layout of `SMCKeyData_t` (80 bytes) follows the long-standing public description used by
/// open-source SMC tools; offsets are written explicitly rather than relying on Swift struct layout.
public final class SMC: SMCAccess, @unchecked Sendable { // all access to `connection` is serialised by `lock`
    private var connection: io_connect_t = 0
    private let lock = NSLock()

    private enum Command: UInt8 { case readBytes = 5, writeBytes = 6, readIndex = 8, readKeyInfo = 9 }
    private enum Offset {
        static let key = 0, keyInfoSize = 28, keyInfoType = 32, keyInfoAttr = 36
        static let result = 40, status = 41, data8 = 42, data32 = 44, bytes = 48
        static let total = 80
    }
    private static let kernelIndex: UInt32 = 2 // kSMCHandleYPCEvent

    public init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SMCError.serviceNotFound }
        defer { IOObjectRelease(service) }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard kr == KERN_SUCCESS else { throw SMCError.openFailed(kr) }
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    // MARK: Public API

    public func keyInfo(_ key: SMCKey) throws -> (size: Int, type: String) {
        var input = [UInt8](repeating: 0, count: Offset.total)
        put32(&input, Offset.key, key.code)
        input[Offset.data8] = Command.readKeyInfo.rawValue
        let out = try call(input)
        let size = Int(get32(out, Offset.keyInfoSize))
        let type = SMCKey(code: get32(out, Offset.keyInfoType)).name
        return (size, type)
    }

    public func read(_ key: SMCKey) throws -> SMCValue {
        let info = try keyInfo(key)
        var input = [UInt8](repeating: 0, count: Offset.total)
        put32(&input, Offset.key, key.code)
        put32(&input, Offset.keyInfoSize, UInt32(info.size))
        input[Offset.data8] = Command.readBytes.rawValue
        let out = try call(input)
        let bytes = Array(out[Offset.bytes..<(Offset.bytes + min(info.size, 32))])
        return SMCValue(key: key, type: info.type, bytes: bytes)
    }

    /// Number of keys the SMC exposes (`#KEY`).
    public func keyCount() throws -> Int {
        let v = try read("#KEY")
        // #KEY is a big-endian ui32 on every firmware seen so far.
        return v.bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    }

    /// Key at a given index (read-only enumeration).
    public func key(at index: Int) throws -> SMCKey {
        var input = [UInt8](repeating: 0, count: Offset.total)
        put32(&input, Offset.data32, UInt32(index))
        input[Offset.data8] = Command.readIndex.rawValue
        let out = try call(input)
        return SMCKey(code: get32(out, Offset.key))
    }

    /// Whether a key exists on this machine (read-only probe).
    public func exists(_ key: SMCKey) -> Bool {
        do { _ = try keyInfo(key); return true } catch { return false }
    }

    /// Writes raw bytes. Requires root AND `SMCWriteGate.enable()`.
    public func write(_ key: SMCKey, bytes: [UInt8]) throws {
        guard SMCWriteGate.isEnabled else { throw SMCError.writesDisabled }
        let info = try keyInfo(key)
        guard info.size == bytes.count else { throw SMCError.sizeMismatch(expected: info.size, got: bytes.count) }
        var input = [UInt8](repeating: 0, count: Offset.total)
        put32(&input, Offset.key, key.code)
        put32(&input, Offset.keyInfoSize, UInt32(info.size))
        input[Offset.data8] = Command.writeBytes.rawValue
        for (i, b) in bytes.enumerated() { input[Offset.bytes + i] = b }
        _ = try call(input)
    }

    // MARK: Plumbing

    private func call(_ input: [UInt8]) throws -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        var output = [UInt8](repeating: 0, count: Offset.total)
        var outSize = Offset.total
        let kr = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(connection, Self.kernelIndex,
                                          inPtr.baseAddress, Offset.total,
                                          outPtr.baseAddress, &outSize)
            }
        }
        guard kr == KERN_SUCCESS else { throw SMCError.callFailed(kr) }
        let result = output[Offset.result]
        if result == 0x84 { throw SMCError.keyNotFound(SMCKey(code: get32(input, Offset.key)).name) }
        guard result == 0 else { throw SMCError.smcResult(result) }
        return output
    }

    // SMC structs are host-endian except the key/type codes, which are UInt32 values as well.
    private func put32(_ buf: inout [UInt8], _ off: Int, _ v: UInt32) {
        withUnsafeBytes(of: v.littleEndian) { for (i, b) in $0.enumerated() { buf[off + i] = b } }
    }
    private func get32(_ buf: [UInt8], _ off: Int) -> UInt32 {
        buf[off..<(off + 4)].enumerated().reduce(0) { $0 | (UInt32($1.element) << (8 * UInt32($1.offset))) }
    }
}
