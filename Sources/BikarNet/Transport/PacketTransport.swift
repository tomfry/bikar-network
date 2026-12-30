import Foundation

/// What the network a device is on can do right now.
public struct NetworkReach: Equatable, Sendable {
    /// There's a network at all.
    public var online = true
    /// IPv4 packets can be sent as they are.
    public var ipv4 = true
    /// The device has a global IPv6 address.
    public var ipv6 = false
    /// An IPv6-only network's gateway to IPv4 (see `NAT64Prefix`), when IPv4 can only be reached through it.
    public var nat64: NAT64Prefix?
    /// Mobile data or a personal hotspot: data costs the user money, so this device shouldn't relay for others.
    public var expensive = false

    public init(online: Bool = true, ipv4: Bool = true, ipv6: Bool = false, nat64: NAT64Prefix? = nil, expensive: Bool = false) {
        self.online = online
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.nat64 = nat64
        self.expensive = expensive
    }

    /// Whether an endpoint of this family can be sent to at all.
    public func canReach(_ ep: Endpoint) -> Bool {
        guard online else { return ep.isLoopback }
        return ep.isV4 ? (ipv4 || nat64 != nil || ep.isLoopback) : (ipv6 || ep.isLoopback)
    }
}

/// Something that moves datagrams: a real UDP socket, or an in-memory network for tests and simulations.
///
/// A transport hides how IPv4 is reached: the node always addresses an IPv4 peer by its IPv4 endpoint, and on an
/// IPv6-only network the transport sends it through the network's gateway and turns the replies back.
public protocol PacketTransport: AnyObject, Sendable {
    var port: UInt16 { get }
    /// What the network can do. Read on the node's queue.
    var reach: NetworkReach { get }
    /// This device's own addresses that others might reach it on (see `HostLookup.localEndpoints`).
    func localEndpoints() -> [Endpoint]
    /// Called on the node's queue for every datagram that arrives.
    func setHandler(_ handler: @escaping @Sendable (Data, Endpoint) -> Void)
    /// Called on the node's queue when `reach` changes (Wi-Fi to mobile data, say).
    func setReachHandler(_ handler: @escaping @Sendable (NetworkReach) -> Void)
    func start()
    @discardableResult func send(_ data: Data, to: Endpoint) -> Bool
    /// Stops at once: nothing more is sent or handed on.
    func close()
    /// After `close`, waits (not on the node's queue) until the port can be used again.
    func waitUntilClosed()
}

extension PacketTransport {
    public func waitUntilClosed() {}
}

public enum NetError: Error, CustomStringConvertible {
    case socket(Int32), bind(Int32)

    public var description: String {
        switch self {
        case .socket(let e): "socket() failed: \(String(cString: strerror(e)))"
        case .bind(let e): "bind() failed: \(String(cString: strerror(e)))"
        }
    }
}
