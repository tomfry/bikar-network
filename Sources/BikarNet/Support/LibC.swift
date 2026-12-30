#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The C library's socket constants and calls, spelt the same on Apple's systems and on Linux (Glibc imports some of
/// them as enums, musl as plain numbers), so the transport and the address code read the same everywhere.
enum LibC {
    #if canImport(Glibc)
    static let datagram = Int32(SOCK_DGRAM.rawValue)
    #else
    static let datagram = SOCK_DGRAM
    #endif
    static let udp = Int32(IPPROTO_UDP)
    static let ipv6 = Int32(IPPROTO_IPV6)
    /// `IFF_UP` and `IFF_LOOPBACK`, the same bits on every system.
    static let interfaceUp: Int32 = 0x1
    static let interfaceLoopback: Int32 = 0x8

    /// Closes a file descriptor (a socket, a lock file): spelt so it can be called from a type with a `close()` of its own.
    static func closeDescriptor(_ fd: Int32) { _ = close(fd) }
}
