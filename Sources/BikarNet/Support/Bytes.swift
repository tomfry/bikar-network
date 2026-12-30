#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Builds a packet: big-endian integers, raw bytes, and short strings and blobs with a length in front.
public struct ByteWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 64) { data = Data(capacity: capacity) }

    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { data.appendBE(v) }
    public mutating func u32(_ v: UInt32) { data.appendBE(v) }
    public mutating func u64(_ v: UInt64) { data.appendBE(v) }
    public mutating func float(_ v: Float) { data.appendBE(v.bitPattern) }
    public mutating func bytes(_ d: Data) { data.append(d) }

    /// Up to 255 bytes, with a one-byte length (longer input is cut).
    public mutating func short(_ d: Data) {
        let cut = d.prefix(255)
        data.append(UInt8(cut.count))
        data.append(cut)
    }

    /// Up to 65,535 bytes, with a two-byte length (longer input is cut).
    public mutating func blob(_ d: Data) {
        let cut = d.prefix(65_535)
        data.appendBE(UInt16(cut.count))
        data.append(cut)
    }

    public mutating func string(_ s: String) { short(Data(s.utf8)) }
}

/// Reads a packet written by `ByteWriter`. Every read is nil past the end, so a short or hostile packet can't
/// crash the reader; callers `guard let` their way through.
public struct ByteReader: Sendable {
    private let data: Data
    private var at: Int

    public init(_ data: Data) {
        self.data = data
        at = data.startIndex
    }

    public var remaining: Int { data.endIndex - at }
    public var isAtEnd: Bool { remaining <= 0 }

    public mutating func u8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { at += 1 }
        return data[at]
    }

    public mutating func u16() -> UInt16? { integer() }
    public mutating func u32() -> UInt32? { integer() }
    public mutating func u64() -> UInt64? { integer() }

    public mutating func float() -> Float? {
        guard let bits: UInt32 = integer() else { return nil }
        let v = Float(bitPattern: bits)
        return v.isFinite ? v : nil
    }

    public mutating func bytes(_ n: Int) -> Data? {
        guard n >= 0, remaining >= n else { return nil }
        defer { at += n }
        return data.subdata(in: at ..< at + n)
    }

    public mutating func short() -> Data? { u8().flatMap { bytes(Int($0)) } }
    public mutating func blob() -> Data? { u16().flatMap { bytes(Int($0)) } }
    public mutating func string() -> String? { short().flatMap { String(data: $0, encoding: .utf8) } }
    /// Everything not yet read.
    public mutating func rest() -> Data { bytes(remaining) ?? Data() }

    private mutating func integer<T: FixedWidthInteger>() -> T? {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { return nil }
        var v: T = 0
        for i in 0..<size { v = v << 8 | T(data[at + i]) }
        at += size
        return v
    }
}

extension Data {
    public mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    /// A big-endian integer at `offset` from the start, or 0 if it runs past the end.
    public func readBE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset + size <= count else { return 0 }
        var v: T = 0
        for i in 0..<size { v = v << 8 | T(self[startIndex + offset + i]) }
        return v
    }

    /// Two lower-case digits a byte.
    public var hex: String {
        String(unsafeUninitializedCapacity: count * 2) { out in
            var i = 0
            for byte in self {
                out[i] = Self.hexDigits[Int(byte >> 4)]
                out[i + 1] = Self.hexDigits[Int(byte & 15)]
                i += 2
            }
            return i
        }
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    public init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 97...102: c - 87
            case 65...70: c - 55
            default: nil
            }
        }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let a = value(chars[i]), let b = value(chars[i + 1]) else { return nil }
            out.append(a << 4 | b)
            i += 2
        }
        self = out
    }

    public func sha1() -> Data { Data(Insecure.SHA1.hash(data: self)) }
    public func sha256() -> Data { Data(SHA256.hash(data: self)) }
}

/// A small, fast, seedable random number generator (SplitMix64), so simulations repeat exactly.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
