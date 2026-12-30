import Foundation

/// An in-memory internet for tests and simulations: every node gets its own addresses, packets arrive after a
/// set latency (with jitter and loss), and nothing touches a real network.
///
/// It also plays the parts of the real internet that break peer-to-peer software, so they can be tested without
/// two phones and two SIM cards: home routers and carrier networks that rewrite addresses (`NAT`), firewalls that
/// only let replies in, networks with no IPv4, and networks that block UDP altogether.
///
/// Not thread-safe: drive it from one queue.
public final class MemorySwitch: @unchecked Sendable {
    /// How a host's network treats its IPv4 traffic.
    public enum NAT: Sendable, Equatable {
        /// A public address of its own: anyone can send to it.
        case open
        /// One public port for everything it sends, and anyone may send to that port. Rare; the easy case.
        case fullCone
        /// One public port for everything it sends, but only an address it has sent to may reply. Most home routers.
        /// Two of these can link by both sending at once ("hole punching").
        case restricted
        /// A different public port for every address it sends to, and only that address may reply. Many mobile and
        /// office networks. Hole punching fails; it needs a peer with an open port, or a relay.
        case symmetric
        /// UDP doesn't get out at all (some office, school and hotel networks).
        case blocked
    }

    public struct Stats: Sendable {
        public var delivered = 0
        public var dropped = 0
        /// Dropped by a NAT or firewall, not by `loss`.
        public var filtered = 0
        public var bytes = 0
    }

    public var latency: Double
    public var jitter: Double
    public var loss: Double
    /// How long a NAT or firewall remembers that a host sent somewhere, in seconds.
    public var mappingTimeout = 60.0
    public private(set) var stats = Stats()

    private var hosts: [Int: MemoryTransport] = [:]
    /// Who owns each public address (a NAT's public address belongs to the host behind it).
    private var owners: [Endpoint: Int] = [:]
    private var inFlight: [(at: Double, data: Data, from: Endpoint, to: Endpoint, host: Int)] = []
    private var nextHost = 1
    private var rng: SplitMix64

    public init(latency: Double = 0.03, jitter: Double = 0.01, loss: Double = 0, seed: UInt64 = 42) {
        self.latency = latency
        self.jitter = jitter
        self.loss = loss
        rng = SplitMix64(seed: seed)
    }

    /// A new host. `v4` is how its IPv4 is treated (nil: it has none); `v6` gives it a global IPv6 address behind
    /// the usual firewall (replies only); `nat64` puts it on an IPv6-only network with a gateway to IPv4.
    public func makeTransport(v4: NAT? = .open, v6: Bool = false, nat64: Bool = false) -> MemoryTransport {
        let id = nextHost
        nextHost += 1
        let t = MemoryTransport(id: id, net: self, nat: nat64 ? nil : v4, v6: v6 || nat64, nat64: nat64)
        hosts[id] = t
        if let ep = t.public4 { owners[ep] = id }
        if let ep = t.address6 { owners[ep] = id }
        return t
    }

    /// Moves a host to another network of the same kind, as when a phone leaves Wi-Fi for mobile data: it gets new
    /// addresses, its old ones stop working, and it's told its network changed.
    public func move(_ t: MemoryTransport) {
        owners = owners.filter { $0.value != t.id }
        let slot = nextHost
        nextHost += 1
        t.rehome(slot: slot)
        if let ep = t.public4 { owners[ep] = t.id }
        if let ep = t.address6 { owners[ep] = t.id }
    }

    func remove(_ t: MemoryTransport) {
        hosts[t.id] = nil
        owners = owners.filter { $0.value != t.id }
    }

    /// A packet leaves `from`. It's dropped here if the host's network won't let it out; otherwise it's on its way,
    /// from the address the outside world will see.
    func send(_ data: Data, from t: MemoryTransport, to: Endpoint, now: Double) {
        guard let source = t.outbound(to: to, now: now, timeout: mappingTimeout, claim: { [self] ep in
            if owners[ep] == nil { owners[ep] = t.id; return true }
            return owners[ep] == t.id
        }) else {
            stats.filtered += 1
            return
        }
        if loss > 0, Double.random(in: 0...1, using: &rng) < loss {
            stats.dropped += 1
            return
        }
        let delay = max(0, latency + Double.random(in: -jitter...jitter, using: &rng))
        guard let owner = owners[to] else { stats.dropped += 1; return }
        inFlight.append((now + delay, data, source, to, owner))
    }

    /// A packet claiming to come from `from`, which anyone on the open internet can send: for testing what forged
    /// addresses can and can't make a node do.
    public func forge(_ data: Data, from: Endpoint, to: Endpoint, now: Double) {
        guard let owner = owners[to] else { return }
        inFlight.append((now + latency, data, from, to, owner))
    }

    /// Delivers every packet due by `now` that its destination's network lets in.
    public func deliver(upTo now: Double) {
        guard !inFlight.isEmpty else { return }
        var due: [(at: Double, data: Data, from: Endpoint, to: Endpoint, host: Int)] = []
        var later: [(at: Double, data: Data, from: Endpoint, to: Endpoint, host: Int)] = []
        for p in inFlight { if p.at <= now { due.append(p) } else { later.append(p) } }
        inFlight = later
        for p in due.sorted(by: { $0.at < $1.at }) {
            guard let t = hosts[p.host] else { stats.dropped += 1; continue }
            guard t.admits(from: p.from, to: p.to, now: now, timeout: mappingTimeout) else { stats.filtered += 1; continue }
            stats.delivered += 1
            stats.bytes += p.data.count
            t.receive(p.data, from: p.from)
        }
    }
}

/// One host on a `MemorySwitch`.
public final class MemoryTransport: PacketTransport, @unchecked Sendable {
    let id: Int
    public let port: UInt16 = 6881
    public let reach: NetworkReach
    /// The simulation clock, set by the driver.
    public var now: () -> Double = { 0 }
    public private(set) var sentBytes = 0
    public private(set) var receivedBytes = 0

    private weak var net: MemorySwitch?
    private let nat: MemorySwitch.NAT?
    private let nat64: Bool
    private var handler: (@Sendable (Data, Endpoint) -> Void)?
    private var reachHandler: (@Sendable (NetworkReach) -> Void)?
    private let hasV6: Bool
    /// Which addresses it has: its own number to begin with, another after each move.
    private var slot: Int
    /// The address the IPv4 internet sees (its own, or its NAT's with the port every destination shares).
    private(set) var public4: Endpoint?
    private(set) var address6: Endpoint?
    /// When this host last sent to each address: what its NAT and firewall let back in.
    private var sentTo: [Endpoint: Double] = [:]
    /// A symmetric NAT's port for each destination, and the destination each port belongs to.
    private var symmetricPorts: [Endpoint: Endpoint] = [:]
    private var symmetricOwners: [Endpoint: Endpoint] = [:]
    private var nextSymmetricPort: UInt16 = 20_000

    init(id: Int, net: MemorySwitch, nat: MemorySwitch.NAT?, v6: Bool, nat64: Bool) {
        self.id = id
        self.net = net
        self.nat = nat
        self.nat64 = nat64
        hasV6 = v6
        slot = id
        reach = NetworkReach(online: true, ipv4: nat != nil && !nat64, ipv6: v6, nat64: nat64 ? .wellKnown : nil)
        assignAddresses()
    }

    /// Public IPv4 space for hosts and NATs alike (45.x.y.z), and documentation space for IPv6.
    private var ip4: UInt32 { 0x2D00_0000 | UInt32(slot) }

    private func assignAddresses() {
        switch (nat64, nat) {
        case (true, _): public4 = Endpoint(v4: ip4, port: 30_000)             // the gateway's address for this host
        case (false, .open?): public4 = Endpoint(v4: ip4, port: 6881)
        case (false, .fullCone?), (false, .restricted?): public4 = Endpoint(v4: ip4, port: 30_000)
        default: public4 = nil                                                   // symmetric (per destination), blocked, none
        }
        address6 = hasV6 ? Endpoint(high: 0x2001_0DB8_0000_0000, low: UInt64(slot), port: 6881) : nil
    }

    func rehome(slot: Int) {
        self.slot = slot
        sentTo = [:]
        symmetricPorts = [:]
        symmetricOwners = [:]
        assignAddresses()
        reachHandler?(reach)
    }

    /// The address a peer on the IPv4 internet would use for this host, when there's one that works for everyone.
    public var endpoint: Endpoint { public4 ?? address6 ?? Endpoint(v4: ip4, port: 0) }
    public var endpoint6: Endpoint? { address6 }

    public func localEndpoints() -> [Endpoint] {
        var out: [Endpoint] = []
        if nat == .open, let ep = public4 { out.append(ep) }
        if let ep = address6 { out.append(ep) }
        return out
    }

    public func setHandler(_ handler: @escaping @Sendable (Data, Endpoint) -> Void) { self.handler = handler }
    public func setReachHandler(_ handler: @escaping @Sendable (NetworkReach) -> Void) { reachHandler = handler }
    public func start() {}

    @discardableResult
    public func send(_ data: Data, to: Endpoint) -> Bool {
        sentBytes += data.count
        net?.send(data, from: self, to: to, now: now())
        return true
    }

    public func close() { net?.remove(self) }

    func receive(_ data: Data, from: Endpoint) {
        receivedBytes += data.count
        handler?(data, from)
    }

    /// The address a packet to `to` leaves from, or nil if this host's network won't carry it. `claim` registers a
    /// new public address with the switch.
    func outbound(to: Endpoint, now: Double, timeout: Double, claim: (Endpoint) -> Bool) -> Endpoint? {
        sentTo = sentTo.filter { now - $0.value < timeout * 2 }
        if to.isV4 {
            if nat64 || nat == .fullCone || nat == .restricted || nat == .open {
                guard let ep = public4 else { return nil }
                sentTo[to] = now
                return ep
            }
            guard nat == .symmetric else { return nil }
            sentTo[to] = now
            if let ep = symmetricPorts[to] { return ep }
            let ep = Endpoint(v4: ip4, port: nextSymmetricPort)
            nextSymmetricPort &+= 1
            guard claim(ep) else { return nil }
            symmetricPorts[to] = ep
            symmetricOwners[ep] = to
            return ep
        }
        guard let ep = address6 else { return nil }
        sentTo[to] = now
        return ep
    }

    /// Whether this host's NAT or firewall lets in a packet from `from`, addressed to its public address `to`.
    func admits(from: Endpoint, to: Endpoint, now: Double, timeout: Double) -> Bool {
        let invited = sentTo[from].map { now - $0 < timeout } ?? false
        if !to.isV4 { return to == address6 && invited }
        if nat64 { return to == public4 && invited }
        switch nat {
        case .open?, .fullCone?: return to == public4
        case .restricted?: return to == public4 && invited
        case .symmetric?: return symmetricOwners[to] == from && invited
        case .blocked?, nil: return false
        }
    }
}
