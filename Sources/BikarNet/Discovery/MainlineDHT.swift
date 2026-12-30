import Foundation

/// A read-only client of BitTorrent's Mainline DHT (BEP 5, with BEP 43's "ro" flag): it looks up which peers
/// have announced a 20-byte topic hash and announces us under it. It never stores anything for anyone else,
/// so phones joining and leaving cost the DHT nothing. The millions of BitTorrent nodes already running it
/// are the network's free, serverless rendezvous.
///
/// The DHT is really two: one of IPv4 nodes and one of IPv6 nodes (BEP 32), which don't mix. A node runs one
/// client for each family its network has; both share the node's one socket.
///
/// Not thread-safe: every call happens on the owning node's queue.
public final class MainlineDHT: @unchecked Sendable {
    public struct Node: Hashable, Sendable {
        public var id: Data
        public var ep: Endpoint
    }

    public struct Stats: Sendable, Equatable {
        public var nodes = 0
        public var queriesSent = 0
        public var responses = 0
        public var lookupsDone = 0
        public var peersFound = 0
        public var announces = 0
        public var bootstrapped = false
        public init() {}
    }

    /// The DHT's public ways in. They're run by BitTorrent's makers, not by Bikar; after the first run a node
    /// starts from the DHT nodes it remembers and needs these only as a fallback.
    public static let routers: [(String, UInt16)] = [
        ("router.bittorrent.com", 6881), ("dht.transmissionbt.com", 6881),
        ("router.utorrent.com", 6881), ("dht.libtorrent.org", 25401),
    ]

    public let family: Endpoint.Family
    let nodeID: Data
    var announcePort: UInt16 = 0
    /// New peers for a topic, as they arrive.
    var onPeers: ((Data, [Endpoint]) -> Void)?
    /// Our own address as a DHT node saw it (most include it in their replies, BEP 42), and which node said so.
    /// Many nodes agreeing means one public port for everything; each seeing a different port means a strict network.
    var onSeen: ((Endpoint, Endpoint) -> Void)?
    public private(set) var stats = Stats()

    private let sendPacket: (Data, Endpoint) -> Void
    private let clock: () -> Double
    /// Queries awaiting an answer, by transaction id: four random bytes each, so a stranger can't guess one, and an
    /// answer counts only from the node it was asked of.
    private var pending: [UInt32: Query] = [:]
    private var table: [Endpoint: (node: Node, seen: Double)] = [:]
    private var routerEndpoints: [Endpoint] = []
    private var lookups: [Data: Lookup] = [:]
    private var lastRefresh: Double = -1e9
    private var pingBudget: TokenBucket

    private struct Query {
        enum Kind { case findNode, getPeers, announce, ping }
        var kind: Kind
        var target: Data?
        var ep: Endpoint
        var sentAt: Double
    }

    private struct Lookup {
        var target: Data
        var announce: Bool
        var candidates: [Node] = []
        var queried: Set<Endpoint> = []
        var tokens: [Node: Data] = [:]
        var inFlight = 0
        var startedAt: Double
        var peers: Set<Endpoint> = []
    }

    init(family: Endpoint.Family = .v4, clock: @escaping () -> Double, send: @escaping (Data, Endpoint) -> Void) {
        self.family = family
        var id = Data(count: 20)
        for i in 0..<20 { id[i] = UInt8.random(in: 0...255) }
        nodeID = id
        self.clock = clock
        sendPacket = send
        pingBudget = TokenBucket(rate: 20, burst: 40, now: clock())
    }

    var isRunningLookup: Bool { !lookups.isEmpty }
    func isLookingUp(_ target: Data) -> Bool { lookups[target] != nil }

    /// Seeds the table with the public routers (resolved off-queue by the caller) and any nodes cached
    /// from last time, then asks them for nodes near our own id.
    func bootstrap(routers all: [Endpoint], cached allCached: [Endpoint]) {
        let routers = all.filter { $0.family == family }, cached = allCached.filter { $0.family == family }
        routerEndpoints = routers
        for ep in cached where table[ep] == nil { table[ep] = (Node(id: Data(), ep: ep), clock() - 600) }
        for ep in routers + cached.prefix(16) { query("find_node", ["target": .bytes(nodeID)], to: ep, kind: .findNode, target: nodeID) }
        lastRefresh = clock()
    }

    /// Good nodes to remember for next launch.
    func cacheableNodes() -> [Endpoint] {
        table.values.filter { !$0.node.id.isEmpty }.sorted { $0.seen > $1.seen }.prefix(64).map(\.node.ep)
    }

    /// Finds peers under `target` (20 bytes). With `announce`, adds us to it at the nodes closest to it.
    func lookup(_ target: Data, announce: Bool) {
        guard target.count == 20, lookups[target] == nil else { return }
        var l = Lookup(target: target, announce: announce, startedAt: clock())
        var seed = table.values.map(\.node).filter { !$0.id.isEmpty }
        seed.sort { Self.closer($0.id, $1.id, to: target) }
        l.candidates = Array(seed.prefix(24))
        if l.candidates.count < 8 {
            for ep in routerEndpoints where !l.candidates.contains(where: { $0.ep == ep }) { l.candidates.append(Node(id: Data(), ep: ep)) }
        }
        lookups[target] = l
        pump(target)
    }

    /// Housekeeping: timeouts, finished lookups, a periodic refresh of the table.
    func tick() {
        let now = clock()
        for (t, q) in pending where now - q.sentAt > 2.5 {
            pending[t] = nil
            if q.kind == .getPeers, let target = q.target, lookups[target] != nil {
                lookups[target]!.inFlight -= 1
                pump(target)
            }
            if !q.ep.isPrivate, let entry = table[q.ep], now - entry.seen > 900 { table[q.ep] = nil }
        }
        for (target, l) in lookups where l.inFlight <= 0 && now - l.startedAt > 1 {
            let unqueried = l.candidates.prefix(8).contains { !l.queried.contains($0.ep) }
            if !unqueried { finish(target) }
        }
        for (target, l) in lookups where now - l.startedAt > 25 { finish(target) }
        if now - lastRefresh > 600 && !table.isEmpty {
            lastRefresh = now
            var random = Data(count: 20)
            for i in 0..<20 { random[i] = UInt8.random(in: 0...255) }
            let near = table.values.map(\.node).filter { !$0.id.isEmpty }.sorted { Self.closer($0.id, $1.id, to: random) }.prefix(4)
            for n in near { query("find_node", ["target": .bytes(random)], to: n.ep, kind: .findNode, target: random) }
        }
        if table.count > 600 {
            let keep = table.values.sorted { $0.seen > $1.seen }.prefix(400)
            table = Dictionary(uniqueKeysWithValues: keep.map { ($0.node.ep, $0) })
        }
        stats.nodes = table.values.filter { !$0.node.id.isEmpty }.count
    }

    // MARK: Packets

    /// Whether a packet looks like a DHT message at all (bencoded dictionaries start with "d").
    static func isDHT(_ data: Data) -> Bool { data.first == UInt8(ascii: "d") }

    /// Handles a DHT message from a node of this client's family. Returns false for anything else.
    func handle(_ data: Data, from ep: Endpoint) -> Bool {
        guard ep.family == family, Self.isDHT(data), let msg = Bencode.decode(data), let y = msg["y"]?.string else { return false }
        switch y {
        case "r":
            guard let t = msg["t"]?.data, t.count == 4, let r = msg["r"] else { return true }
            let id = t.readBE(UInt32.self, at: 0)
            guard pending[id]?.ep == ep, let q = pending.removeValue(forKey: id) else { return true }
            stats.responses += 1
            if let ip = msg["ip"]?.data, let seen = Endpoint(compact: ip), seen.family == family, seen.isGlobal { onSeen?(seen, ep) }
            if let nid = r["id"]?.data, nid.count == 20 {
                table[ep] = (Node(id: nid, ep: ep), clock())
                if !stats.bootstrapped { stats.bootstrapped = true }
            }
            let nodes = Self.parseNodes(r[family == .v4 ? "nodes" : "nodes6"]?.data, family: family)
            for n in nodes where table[n.ep] == nil && table.count < 800 { table[n.ep] = (n, clock() - 300) }
            if q.kind == .getPeers, let target = q.target, lookups[target] != nil {
                lookups[target]!.inFlight -= 1
                let responder = Node(id: r["id"]?.data ?? Data(), ep: ep)
                if let token = r["token"]?.data { lookups[target]!.tokens[responder] = token }
                var fresh: [Endpoint] = []
                for v in r["values"]?.list ?? [] {
                    if let d = v.data, let p = Endpoint(compact: d), p.family == family, p.isGlobal, !lookups[target]!.peers.contains(p) {
                        lookups[target]!.peers.insert(p)
                        fresh.append(p)
                    }
                }
                for n in nodes where !lookups[target]!.queried.contains(n.ep) && !lookups[target]!.candidates.contains(where: { $0.ep == n.ep }) {
                    lookups[target]!.candidates.append(n)
                }
                lookups[target]!.candidates.sort { Self.closer($0.id, $1.id, to: target) }
                if lookups[target]!.candidates.count > 64 { lookups[target]!.candidates.removeLast(lookups[target]!.candidates.count - 64) }
                if !fresh.isEmpty {
                    stats.peersFound += fresh.count
                    onPeers?(target, fresh)
                }
                pump(target)
            } else if q.kind == .announce {
                stats.announces += 1
            }
        case "e":
            if let t = msg["t"]?.data, t.count == 4 {
                let id = t.readBE(UInt32.self, at: 0)
                if pending[id]?.ep == ep, let q = pending.removeValue(forKey: id), q.kind == .getPeers, let target = q.target, lookups[target] != nil {
                    lookups[target]!.inFlight -= 1
                    pump(target)
                }
            }
        case "q":
            // We're read-only, but answer pings so NATs and curious nodes see a live endpoint.
            if msg["q"]?.string == "ping", let t = msg["t"] {
                // Never more than arrived (nobody can use us to flood a third party), and only so many a second.
                let reply = Bencode.encode(.dict(["t": t, "y": BValue("r"), "r": .dict(["id": .bytes(nodeID)])]))
                if reply.count <= data.count, pingBudget.take(now: clock()) { sendPacket(reply, ep) }
            }
        default:
            break
        }
        return true
    }

    // MARK: Internals

    private func pump(_ target: Data) {
        guard var l = lookups[target] else { return }
        var i = 0
        while l.inFlight < 4 && i < min(l.candidates.count, 16) {
            let n = l.candidates[i]
            i += 1
            guard !l.queried.contains(n.ep) else { continue }
            l.queried.insert(n.ep)
            l.inFlight += 1
            query("get_peers", ["info_hash": .bytes(target)], to: n.ep, kind: .getPeers, target: target)
        }
        lookups[target] = l
    }

    private func finish(_ target: Data) {
        guard let l = lookups.removeValue(forKey: target) else { return }
        stats.lookupsDone += 1
        guard l.announce else { return }
        let best = l.tokens.keys.filter { !$0.id.isEmpty }.sorted { Self.closer($0.id, $1.id, to: target) }.prefix(8)
        for n in best {
            guard let token = l.tokens[n] else { continue }
            query("announce_peer", ["info_hash": .bytes(target), "port": .int(Int(announcePort)), "implied_port": .int(1), "token": .bytes(token)],
                  to: n.ep, kind: .announce, target: target)
        }
    }

    private func query(_ name: String, _ args: [String: BValue], to ep: Endpoint, kind: Query.Kind, target: Data?) {
        var tid = UInt32.random(in: 0...UInt32.max)
        while pending[tid] != nil { tid = UInt32.random(in: 0...UInt32.max) }
        var a = args
        a["id"] = .bytes(nodeID)
        // Ask for nodes of our own family, whichever family the node we're asking prefers to answer with.
        if name == "find_node" || name == "get_peers" { a["want"] = .list([BValue(family == .v4 ? "n4" : "n6")]) }
        var t = Data(capacity: 4)
        t.appendBE(tid)
        let msg: BValue = .dict(["t": .bytes(t), "y": BValue("q"),
                                 "q": BValue(name), "a": .dict(a), "ro": .int(1)])
        pending[tid] = Query(kind: kind, target: target, ep: ep, sentAt: clock())
        stats.queriesSent += 1
        sendPacket(Bencode.encode(msg), ep)
    }

    /// The "compact node info" in a reply: 20 bytes of id, then an address (6 bytes for IPv4, 18 for IPv6).
    static func parseNodes(_ data: Data?, family: Endpoint.Family = .v4) -> [Node] {
        guard let data else { return [] }
        let b = [UInt8](data)
        let width = family == .v4 ? 26 : 38
        var out: [Node] = []
        var i = 0
        while i + width <= b.count {
            let id = Data(b[i..<(i + 20)])
            if let ep = Endpoint(compact: Data(b[(i + 20)..<(i + width)])), ep.family == family, ep.isGlobal { out.append(Node(id: id, ep: ep)) }
            i += width
        }
        return out
    }

    /// Is `a` closer to `target` than `b` by XOR distance? Unknown ids (routers) sort last.
    static func closer(_ a: Data, _ b: Data, to target: Data) -> Bool {
        if a.isEmpty { return false }
        if b.isEmpty { return true }
        let x = [UInt8](a), y = [UInt8](b), t = [UInt8](target)
        for i in 0..<min(20, x.count, y.count, t.count) {
            let da = x[i] ^ t[i], db = y[i] ^ t[i]
            if da != db { return da < db }
        }
        return false
    }
}
