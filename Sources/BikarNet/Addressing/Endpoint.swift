import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// An IP address (version 4 or 6) and a UDP port.
///
/// The address is kept as IPv6's 16 bytes; an IPv4 address is held in its "mapped" form (`::ffff:a.b.c.d`),
/// which is also how a dual-stack socket presents it. So one type, one socket and one peer table serve both.
public struct Endpoint: Hashable, Sendable, Comparable, CustomStringConvertible {
    public enum Family: UInt8, Sendable { case v4 = 4, v6 = 6 }

    /// The address's first and last eight bytes, big-endian.
    public let high: UInt64
    public let low: UInt64
    public var port: UInt16

    public init(high: UInt64, low: UInt64, port: UInt16) {
        self.high = high
        self.low = low
        self.port = port
    }

    /// An IPv4 address (in host byte order: 1.2.3.4 is 0x01020304).
    public init(v4: UInt32, port: UInt16) {
        self.init(high: 0, low: 0xFFFF_0000_0000 | UInt64(v4), port: port)
    }

    /// The sixteen bytes of an IPv6 address (or of a mapped IPv4 one).
    public init?(bytes: some Collection<UInt8>, port: UInt16) {
        guard bytes.count == 16 else { return nil }
        var hi: UInt64 = 0, lo: UInt64 = 0
        for (i, b) in bytes.enumerated() {
            if i < 8 { hi = hi << 8 | UInt64(b) } else { lo = lo << 8 | UInt64(b) }
        }
        self.init(high: hi, low: lo, port: port)
    }

    /// "1.2.3.4:5678" or "[2001:db8::1]:5678".
    public init?(_ text: String) {
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]"), text[text.index(after: close)...].hasPrefix(":"),
                  let port = UInt16(text[text.index(close, offsetBy: 2)...]) else { return nil }
            var addr = in6_addr()
            guard inet_pton(AF_INET6, String(text[text.index(after: text.startIndex)..<close]), &addr) == 1 else { return nil }
            let bytes = withUnsafeBytes(of: &addr) { Array($0) }
            self.init(bytes: bytes, port: port)
        } else {
            let parts = text.split(separator: ":")
            guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
            let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
            guard octets.count == 4 else { return nil }
            self.init(v4: octets.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, port: port)
        }
    }

    public static let loopback4: UInt32 = 0x7F00_0001
    /// This machine, on a port (IPv4 loopback).
    public static func local(port: UInt16) -> Endpoint { Endpoint(v4: loopback4, port: port) }

    // MARK: Reading it

    public var isV4: Bool { high == 0 && low >> 32 == 0xFFFF }
    public var family: Family { isV4 ? .v4 : .v6 }
    /// The IPv4 address in host byte order, if this is one.
    public var v4: UInt32? { isV4 ? UInt32(truncatingIfNeeded: low) : nil }

    public var bytes: [UInt8] {
        (0..<16).map { i in UInt8(truncatingIfNeeded: (i < 8 ? high : low) >> UInt64((7 - i % 8) * 8)) }
    }

    /// The address without its port: "1.2.3.4" or "2001:db8::1".
    public var host: String {
        if let ip = v4 { return "\(ip >> 24 & 255).\(ip >> 16 & 255).\(ip >> 8 & 255).\(ip & 255)" }
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: bytes) }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buffer, socklen_t(buffer.count)) != nil else { return "?" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public var description: String { isV4 ? "\(host):\(port)" : "[\(host)]:\(port)" }

    /// Where the address is, ignoring the port: the IPv4 address, or an IPv6 address's /64 network (one home, or
    /// one phone). For limiting how much one place can ask of us, whatever ports it uses.
    public var site: Endpoint { isV4 ? Endpoint(high: high, low: low, port: 0) : Endpoint(high: high, low: 0, port: 0) }

    /// The network it's in, for sharing out what's scarce (links, relay seats, a ledger's day): the IPv4 address, or an IPv6
    /// address's /48, which one customer can hold whole, all 65,536 /64s of it. A mobile network's riders may share one,
    /// as they do an IPv4 address.
    public var area: Endpoint { isV4 ? site : Endpoint(high: high & ~0xFFFF, low: 0, port: 0) }

    public var isLoopback: Bool {
        if let ip = v4 { return ip >> 24 == 127 }
        return high == 0 && low == 1
    }

    /// An address that only means something on its own network: private, link-local, loopback or carrier-grade NAT
    /// space in IPv4; link-local or unique-local in IPv6. It can't be reached from the internet.
    public var isPrivate: Bool {
        if let ip = v4 {
            let a = ip >> 24, b = ip >> 16 & 0xFF
            return a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                || (a == 169 && b == 254) || (a == 100 && (64...127).contains(b))
        }
        let top = high >> 48
        return isLoopback || top & 0xFFC0 == 0xFE80 || top & 0xFE00 == 0xFC00
    }

    /// Something a packet can be sent to: a real address and port, not "any", multicast or broadcast.
    public var isUsable: Bool {
        guard port != 0 else { return false }
        if let ip = v4 { return ip != 0 && ip >> 24 != 0 && ip >> 28 != 0xE && ip != 0xFFFF_FFFF }
        return !(high == 0 && low == 0) && high >> 56 != 0xFF
    }

    /// Reachable from anywhere on the internet (given a way through any firewall): usable and not private.
    public var isGlobal: Bool { isUsable && !isPrivate }

    public static func < (a: Endpoint, b: Endpoint) -> Bool { (a.high, a.low, a.port) < (b.high, b.low, b.port) }

    // MARK: On the wire

    /// Bikar's own form: a family byte (4 or 6), the address (4 or 16 bytes), the port.
    public func write(to w: inout ByteWriter) {
        if let ip = v4 {
            w.u8(Family.v4.rawValue)
            w.u32(ip)
        } else {
            w.u8(Family.v6.rawValue)
            w.u64(high)
            w.u64(low)
        }
        w.u16(port)
    }

    public init?(from r: inout ByteReader) {
        guard let family = r.u8() else { return nil }
        switch family {
        case Family.v4.rawValue:
            guard let ip = r.u32(), let port = r.u16() else { return nil }
            self.init(v4: ip, port: port)
        case Family.v6.rawValue:
            guard let hi = r.u64(), let lo = r.u64(), let port = r.u16() else { return nil }
            self.init(high: hi, low: lo, port: port)
        default:
            return nil
        }
    }

    /// BitTorrent's "compact" form: the address (4 or 16 bytes) then the port, both big-endian.
    public var compact: Data {
        var w = ByteWriter(capacity: 18)
        if let ip = v4 { w.u32(ip) } else { w.u64(high); w.u64(low) }
        w.u16(port)
        return w.data
    }

    /// From BitTorrent's compact form: 6 bytes for IPv4, 18 for IPv6.
    public init?(compact d: Data) {
        var r = ByteReader(d)
        switch d.count {
        case 6:
            guard let ip = r.u32(), let port = r.u16() else { return nil }
            self.init(v4: ip, port: port)
        case 18:
            guard let hi = r.u64(), let lo = r.u64(), let port = r.u16() else { return nil }
            self.init(high: hi, low: lo, port: port)
        default:
            return nil
        }
    }
}

extension Endpoint: Codable {
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let ep = Endpoint(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an address: \(text)"))
        }
        self = ep
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}
