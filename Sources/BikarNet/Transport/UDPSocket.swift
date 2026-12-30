import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// One non-blocking UDP socket for IPv4 and IPv6 together ("dual-stack"), read with a dispatch source. Every
/// packet the node sends and receives (peer traffic and DHT queries alike) goes through it, so the port the outside
/// world sees is the port peers can reach.
///
/// It watches the network (`NWPathMonitor`; on Linux, a server's network is taken as it is at the start) and keeps
/// `reach` up to date. On an IPv6-only network it finds the
/// gateway's prefix and sends IPv4 through it, so the node above never has to know.
public final class UDPSocket: PacketTransport, @unchecked Sendable {
    public let port: UInt16
    public private(set) var reach = NetworkReach()

    private let fd: Int32
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var handler: (@Sendable (Data, Endpoint) -> Void)?
    private var reachHandler: (@Sendable (NetworkReach) -> Void)?
    #if canImport(Network)
    private var monitor: NWPathMonitor?
    #else
    private var addressTimer: DispatchSourceTimer?
    #endif
    private var closed = false
    /// Left when the descriptor is closed.
    private let released = DispatchGroup()

    /// Binds `requested` (0 lets the system choose). Everything after `init` happens on `queue`.
    public init(port requested: UInt16 = 0, queue: DispatchQueue) throws {
        self.queue = queue
        // Never a node on the network that takes every packet as genuine.
        guard NetSimulation.mayOpenSocket() else { throw NetError.socket(EPERM) }
        let s = socket(AF_INET6, LibC.datagram, LibC.udp)
        guard s >= 0 else { throw NetError.socket(errno) }
        var off: Int32 = 0, on: Int32 = 1
        // Dual-stack: IPv4 peers appear as mapped addresses (::ffff:a.b.c.d) on the same socket.
        setsockopt(s, LibC.ipv6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        // Not SO_REUSEADDR on Linux: there it lets a second process bind the same UDP port, and take the first one's packets.
        #if canImport(Darwin)
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var buffer: Int32 = 1 << 20
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in6()
        #if canImport(Darwin)
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        #endif
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = requested.bigEndian
        addr.sin6_addr = in6_addr()
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard ok == 0 else {
            let e = errno
            LibC.closeDescriptor(s)
            throw NetError.bind(e)
        }
        var bound = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        port = UInt16(bigEndian: bound.sin6_port)
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK)
        fd = s
    }

    public func localEndpoints() -> [Endpoint] { HostLookup.localEndpoints(port: port) }
    public func setHandler(_ handler: @escaping @Sendable (Data, Endpoint) -> Void) { self.handler = handler }
    public func setReachHandler(_ handler: @escaping @Sendable (NetworkReach) -> Void) { reachHandler = handler }

    public func start() {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.drain() }
        // The descriptor is closed only once the source has let go of it: closed sooner, the system could give its number
        // to another file while it's still being watched.
        released.enter()
        src.setCancelHandler { [fd, released] in
            LibC.closeDescriptor(fd)
            released.leave()
        }
        src.resume()
        source = src
        #if canImport(Network)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in self?.pathChanged(path) }
        monitor.start(queue: queue)
        self.monitor = monitor
        #else
        // A server: online, with IPv4, with IPv6 if it has a global address, and never on metered data. The address may
        // come after the relay starts (the router's announcement of it is awaited by nobody), so it's looked for each minute.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 60)
        timer.setEventHandler { [weak self] in self?.lookForIPv6() }
        timer.resume()
        addressTimer = timer
        #endif
    }

    #if !canImport(Network)
    private func lookForIPv6() {
        guard !closed else { return }
        let v6 = localEndpoints().contains { !$0.isV4 && !$0.isPrivate }
        setReach(NetworkReach(online: true, ipv4: true, ipv6: v6, nat64: nil, expensive: false))
        if v6 {
            addressTimer?.cancel()
            addressTimer = nil
        }
    }
    #endif

    #if canImport(Network)
    /// The network changed. On one with IPv6 but no IPv4, the gateway's prefix is looked up (a DNS query, so off
    /// this queue) before IPv4 peers can be reached again.
    private func pathChanged(_ path: NWPath) {
        var next = NetworkReach(online: path.status == .satisfied, ipv4: path.supportsIPv4, ipv6: path.supportsIPv6,
                                nat64: nil, expensive: path.isExpensive)
        // Keep a prefix already found for this kind of network until the lookup below says otherwise.
        if !next.ipv4, next.ipv6 { next.nat64 = reach.nat64 }
        setReach(next)
        guard next.online, !next.ipv4, next.ipv6 else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let prefix = NAT64Prefix.discover()
            guard let self else { return }
            self.queue.async {
                guard !self.reach.ipv4, self.reach.ipv6 else { return }
                var updated = self.reach
                updated.nat64 = prefix
                self.setReach(updated)
            }
        }
    }
    #endif

    private func setReach(_ next: NetworkReach) {
        guard next != reach else { return }
        reach = next
        reachHandler?(next)
    }

    private func drain() {
        // As big as the largest packet the protocol allows; a smaller buffer would silently cut long ones short.
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        for _ in 0..<256 where !closed {
            var from = sockaddr_in6()
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let n = buffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, raw.baseAddress, raw.count, 0, $0, &len) }
                }
            }
            if n <= 0 { return }
            let source = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Endpoint(sockaddr: $0) } }
            guard var ep = source else { continue }
            // A packet from the IPv4 internet, through the gateway: name it by the IPv4 address it came from.
            if let v4 = reach.nat64?.extract(ep) { ep = v4 }
            handler?(Data(buffer[0..<n]), ep)
        }
    }

    @discardableResult
    public func send(_ data: Data, to ep: Endpoint) -> Bool {
        guard !closed, ep.isUsable || ep.isLoopback else { return false }
        var target = ep
        // No IPv4 here: go through the network's gateway (the local network and this machine never need it).
        if ep.isV4, !reach.ipv4, !ep.isPrivate, let via = reach.nat64?.synthesize(ep) { target = via }
        var addr = target.sockaddr6
        let sent = data.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        return sent == data.count
    }

    public func close() {
        guard !closed else { return }
        closed = true
        #if canImport(Network)
        monitor?.cancel()
        monitor = nil
        #else
        addressTimer?.cancel()
        addressTimer = nil
        #endif
        if let source { source.cancel() } else { LibC.closeDescriptor(fd) }
        source = nil
    }

    public func waitUntilClosed() { _ = released.wait(timeout: .now() + 1) }

    deinit { close() }
}
