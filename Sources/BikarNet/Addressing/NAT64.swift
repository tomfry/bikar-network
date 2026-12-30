import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The way to IPv4 from a network that only has IPv6.
///
/// Many mobile networks give a phone no IPv4 address at all. They run a gateway (NAT64) instead: a packet sent to
/// a special IPv6 address that has an IPv4 address in its last four bytes comes out the other side as IPv4. The
/// first twelve bytes of that special address are the network's "prefix", and the network tells you what it is by
/// how it answers a DNS lookup of the name `ipv4only.arpa` (RFC 7050).
public struct NAT64Prefix: Hashable, Sendable {
    /// The first eight bytes of the prefix, and the next four (in the top half of a 64-bit word).
    public let high: UInt64
    public let mid: UInt32

    public init(high: UInt64, mid: UInt32) {
        self.high = high
        self.mid = mid
    }

    /// The prefix most networks use when they don't choose their own: `64:ff9b::/96`.
    public static let wellKnown = NAT64Prefix(high: 0x0064_FF9B_0000_0000, mid: 0)

    /// The IPv6 address that reaches an IPv4 endpoint through the gateway.
    public func synthesize(_ ep: Endpoint) -> Endpoint? {
        guard let ip = ep.v4 else { return nil }
        return Endpoint(high: high, low: UInt64(mid) << 32 | UInt64(ip), port: ep.port)
    }

    /// The IPv4 endpoint behind one of the gateway's addresses, or nil if the address isn't the gateway's.
    public func extract(_ ep: Endpoint) -> Endpoint? {
        guard !ep.isV4, ep.high == high, UInt32(truncatingIfNeeded: ep.low >> 32) == mid else { return nil }
        return Endpoint(v4: UInt32(truncatingIfNeeded: ep.low), port: ep.port)
    }

    /// `ipv4only.arpa` always has these two IPv4 addresses, so an IPv6 answer that ends in one of them gives the
    /// prefix away.
    static let probes: [UInt32] = [0xC000_00AA, 0xC000_00AB]

    /// The prefix an IPv6 answer for `ipv4only.arpa` reveals, if it's a /96 one (the kind every phone network uses).
    public static func from(answer ep: Endpoint) -> NAT64Prefix? {
        guard !ep.isV4, probes.contains(UInt32(truncatingIfNeeded: ep.low)) else { return nil }
        return NAT64Prefix(high: ep.high, mid: UInt32(truncatingIfNeeded: ep.low >> 32))
    }

    /// Asks the network for its prefix. Blocks on a DNS lookup: call off the main thread and off the node's queue.
    /// Nil on a network with no gateway (one that has IPv4, or none at all).
    public static func discover() -> NAT64Prefix? {
        for ep in HostLookup.resolve("ipv4only.arpa", port: 1, families: [.v6]) {
            if let prefix = from(answer: ep) { return prefix }
        }
        return nil
    }
}

public enum HostLookup {
    /// A host name's addresses. Blocks: call off the main thread.
    public static func resolve(_ host: String, port: UInt16, families: Set<Endpoint.Family> = [.v4, .v6]) -> [Endpoint] {
        var hints = addrinfo()
        hints.ai_family = families.count == 2 ? AF_UNSPEC : (families.contains(.v4) ? AF_INET : AF_INET6)
        hints.ai_socktype = LibC.datagram
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(res) }
        var out: Set<Endpoint> = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            if let sa = ai.pointee.ai_addr, let ep = Endpoint(sockaddr: sa, port: port) { out.insert(ep) }
            p = ai.pointee.ai_next
        }
        return out.sorted()
    }

    /// This device's own addresses that peers might reach it on: IPv4 on the local network (Wi-Fi, Ethernet) and
    /// global IPv6 on any interface (Wi-Fi or mobile data). `port` is the UDP port they'd be reached on.
    public static func localEndpoints(port: UInt16) -> [Endpoint] {
        var out: Set<Endpoint> = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = p {
            defer { p = ifa.pointee.ifa_next }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & LibC.interfaceUp != 0, flags & LibC.interfaceLoopback == 0, let sa = ifa.pointee.ifa_addr,
                  let ep = Endpoint(sockaddr: sa, port: port) else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            if ep.isV4 {
                // Wi-Fi and Ethernet only: a mobile interface's IPv4 address is the carrier's private one.
                if name.hasPrefix("en") || name.hasPrefix("bridge") { out.insert(ep) }
            } else if ep.isGlobal {
                out.insert(ep)
            }
        }
        return out.sorted()
    }
}

extension Endpoint {
    /// From a socket address (IPv4 or IPv6); `port` overrides the address's own when given.
    init?(sockaddr sa: UnsafePointer<sockaddr>, port: UInt16? = nil) {
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            self.init(v4: UInt32(bigEndian: sin.sin_addr.s_addr), port: port ?? UInt16(bigEndian: sin.sin_port))
        case AF_INET6:
            var sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            let bytes = withUnsafeBytes(of: &sin6.sin6_addr) { Array($0) }
            self.init(bytes: bytes, port: port ?? UInt16(bigEndian: sin6.sin6_port))
        default:
            return nil
        }
    }

    /// As an IPv6 socket address (an IPv4 endpoint in its mapped form), for a dual-stack socket.
    var sockaddr6: sockaddr_in6 {
        var sin6 = sockaddr_in6()
        #if canImport(Darwin)
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        #endif
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = port.bigEndian
        let b = bytes
        withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: b) }
        return sin6
    }
}
