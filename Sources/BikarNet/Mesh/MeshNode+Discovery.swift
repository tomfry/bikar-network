import Foundation

// Finding peers. Four ways in, from widest to nearest:
//
// - **Seeds and remembered anchors**: addresses to greet at the start (given in the config, or kept from last time).
// - **The DHT**: BitTorrent's, used as a noticeboard. Each node announces itself under a topic for the whole
//   network and one for its channel, and looks up who else has. One client per IP family the network has.
// - **Bonjour**: other nodes on the same local network.
// - **Peer exchange**: linked peers tell each other who they're linked to, nearest first. Once a node has one
//   link this is how it finds the rest, and it's the only way that carries IPv6 addresses to IPv4 peers and back.
extension MeshNode {
    /// The 20-byte DHT topic for the whole network, or for one channel of it.
    static func topic(_ network: String, _ name: String) -> Data { Data("bikarnet/\(network)/\(name)".utf8).sha1() }

    func startDiscovery() {
        found(config.seeds + config.cache.anchors, source: "seed")
        if !config.seedHosts.isEmpty || config.useDHT {
            let hosts = config.seedHosts, wantRouters = config.useDHT, extraRouters = config.routerHosts
            DispatchQueue.global(qos: .utility).async { [weak self] in
                func named(_ text: String) -> (String, UInt16)? {
                    let parts = text.split(separator: ":")
                    guard let host = parts.first else { return nil }
                    return (String(host), parts.count > 1 ? UInt16(parts[1]) ?? 6881 : 6881)
                }
                var seeds: [Endpoint] = []
                for (host, port) in hosts.compactMap(named) { seeds += HostLookup.resolve(host, port: port) }
                var routers: [Endpoint] = []
                if wantRouters {
                    for (h, p) in MainlineDHT.routers + extraRouters.compactMap(named) { routers += HostLookup.resolve(h, port: p) }
                    var seen = Set<Endpoint>()
                    routers = routers.filter { seen.insert($0).inserted }
                }
                guard let self else { return }
                let foundSeeds = seeds, foundRouters = routers
                self.queue.async {
                    self.found(foundSeeds, source: "seed")
                    self.routers = foundRouters
                    self.restartDHT()
                }
            }
        }
        if config.useDHT { restartDHT() }
        if config.useLAN {
            let port = transport.port
            let lan = LocalDiscovery(serviceType: config.localService, name: "bikar-\(identity.shortID)-\(UInt16.random(in: 0...9999))",
                                     port: port, network: config.network, advertise: card.role != .observer, queue: queue,
                                     addresses: { HostLookup.localEndpoints(port: port) }) { [weak self] eps in
                self?.found(eps, source: "lan")
            }
            lan.start()
            self.lan = lan
        }
    }

    /// Makes the DHT clients the network can use (one per IP family) and points them at the routers and the
    /// nodes remembered from last time. Called at the start and whenever the network changes.
    func restartDHT() {
        guard config.useDHT, running else { return }
        let reach = transport.reach
        func make(_ family: Endpoint.Family) -> MainlineDHT {
            let dht = MainlineDHT(family: family, clock: clock) { [weak self] data, ep in self?.raw(data, to: ep) }
            dht.announcePort = transport.port
            dht.onPeers = { [weak self] _, eps in self?.found(eps, source: "dht") }
            // What DHT nodes see of us counts like what peers see: it tells the kind of router we're behind before
            // there's a single peer to ask.
            dht.onSeen = { [weak self] seen, node in self?.noteSeen(seen, by: Data("dht \(node)".utf8)) }
            return dht
        }
        // IPv4's DHT is reachable with IPv4, or through an IPv6-only network's gateway.
        if reach.ipv4 || reach.nat64 != nil { if dht4 == nil { dht4 = make(.v4) } } else { dht4 = nil }
        if reach.ipv6 { if dht6 == nil { dht6 = make(.v6) } } else { dht6 = nil }
        let cached = (dht4?.cacheableNodes() ?? []) + (dht6?.cacheableNodes() ?? []) + config.cache.dhtNodes
        dht4?.bootstrap(routers: routers, cached: cached)
        dht6?.bootstrap(routers: routers, cached: cached)
        lastLookup = [:]
    }

    func lookups(_ now: Double) {
        guard now - startedAt > 1.5, now - lastLookups >= 0.25 else { return }
        lastLookups = now
        let linked = linkedPeers
        for dht in [dht4, dht6].compactMap({ $0 }) where !routers.isEmpty || dht.stats.bootstrapped || dht.stats.nodes > 0 {
            let tag = Data([dht.family.rawValue])
            func due(_ topic: Data, every: Double) -> Bool {
                guard now - (lastLookup[topic + tag] ?? -1e9) > every, !dht.isLookingUp(topic) else { return false }
                lastLookup[topic + tag] = now
                return true
            }
            let net = Self.topic(config.network, "net")
            if due(net, every: linked.count < 4 ? 25 : 120) { dht.lookup(net, announce: card.role != .observer) }
            if channel > 0 {
                let topic = Self.topic(config.network, "channel/\(channel)")
                let here = linked.filter { $0.channel == channel }.count
                if due(topic, every: here < 3 ? 20 : 90) { dht.lookup(topic, announce: true) }
            }
            if card.role == .observer {
                // A monitor watches every channel's rendezvous, one lookup at a time.
                for c in 1...UInt8(48) {
                    let topic = Self.topic(config.network, "channel/\(c)")
                    if due(topic, every: 180) {
                        dht.lookup(topic, announce: false)
                        break
                    }
                }
            }
        }
    }

    // MARK: Addresses

    /// Records where someone says they see us.
    func noteSeen(_ ep: Endpoint, by reporter: Data) {
        guard !ep.isPrivate else { return }
        selfSeen.note(ep, by: reporter, now: clock())
    }

    /// This node's address as the outside world sees it, per family: the one most reports agree on. On a strict
    /// network no two agree, and there's no single address worth telling anyone.
    var publicEndpoints: [Endpoint] {
        var out: [Endpoint] = []
        for family in [Endpoint.Family.v4, .v6] {
            let reports = selfSeen.counts.filter { $0.key.family == family }
            guard let best = reports.max(by: { $0.value < $1.value }) else { continue }
            if best.value >= 2 || reports.count == 1 { out.append(best.key) }
        }
        return out
    }

    /// This device's own addresses (see `localCache`).
    var localEndpoints: [Endpoint] {
        let now = clock()
        if now - localCache.at > 5 { localCache = (now, transport.localEndpoints()) }
        return localCache.endpoints
    }

    /// The addresses to put in a greeting to `ep` (nil: one going through a relay): what peers say they see, then this
    /// device's own (global IPv6, and its IPv4 one). Its address on the local network goes only to a device on it:
    /// nobody else could use it, and it's nobody else's business.
    func ownAddresses(for ep: Endpoint?) -> [Endpoint] {
        var out = publicEndpoints
        let local = localEndpoints.filter { ep?.isPrivate == true || !$0.isPrivate }
        for ep in local.filter({ !$0.isV4 }).prefix(1) + local.filter(\.isV4).prefix(1) where !out.contains(ep) { out.append(ep) }
        return Array(out.prefix(4))
    }

    func isSelf(_ ep: Endpoint) -> Bool {
        if ep.port == transport.port, ep.isLoopback { return true }
        if localEndpoints.contains(ep) { return true }
        return publicEndpoints.contains(ep)
    }

    /// The most addresses to try at one place on the internet at a time: a DHT answer can name every port of one.
    static let probesPerSite = 64

    /// Addresses that might be nodes: greet each until it answers or we give up.
    func found(_ eps: [Endpoint], source: String) {
        guard running else { return }
        let reach = transport.reach
        let known = Set(peers.values.filter(\.linked).compactMap(\.endpoint))
        var bySite = Dictionary(grouping: probes.keys, by: \.site).mapValues(\.count)
        for ep in eps where ep.isUsable && !isSelf(ep) && !known.contains(ep) && reach.canReach(ep) {
            if probes[ep] == nil {
                guard probes.count < 2000, ep.isPrivate || bySite[ep.site, default: 0] < Self.probesPerSite else { continue }
                bySite[ep.site, default: 0] += 1
                probes[ep] = Probe(attempts: 0, next: 0, source: source)
            } else if probes[ep]!.attempts > 6 {
                probes[ep]!.attempts = 0
            }
        }
    }

    // MARK: Peer exchange

    /// How a linked peer is described to `target`: its key, where it is, and the addresses that reach it.
    func entry(for p: Peer, to target: Peer?) -> PeerEntry? {
        var eps: [Endpoint] = []
        if let ep = p.endpoint { eps.append(ep) }
        for ep in p.candidates where !eps.contains(ep) { eps.append(ep) }
        // Addresses the whole internet can use first; a local-network one last, and only to a peer on our local network.
        eps = eps.filter(\.isGlobal) + (target?.lan == true ? eps.filter { !$0.isGlobal && !$0.isLoopback }.prefix(1) : [])
        guard !eps.isEmpty else { return nil }
        return PeerEntry(key: p.key, role: p.role, relays: p.relays, channel: p.channel, position: p.position, endpoints: Array(eps.prefix(3)))
    }

    /// The peers worth telling `target` about: the ones we reach directly, nearest it first.
    private func entries(for target: Peer, limit: Int = 24) -> [PeerEntry] {
        linkedPeers.filter { $0.isDirect && !$0.isObserver && $0.key != target.key }
            .sorted { a, b in
                let da = a.channel == target.channel && target.channel > 0 ? abs(a.position - target.position) : .infinity
                let db = b.channel == target.channel && target.channel > 0 ? abs(b.position - target.position) : .infinity
                if da != db { return da < db }
                // Elsewhere, relays first: they're everyone's way in.
                return a.relays && !b.relays
            }
            .prefix(limit).compactMap { entry(for: $0, to: target) }
    }

    func exchangePeersIfDue(_ now: Double) {
        guard card.role != .observer, now - lastPEX > 2 else { return }
        let nearLinks = linkedPeers.filter { isNear($0, within: 400) }.count
        let every: Double = card.role == .relay ? 2 : (nearLinks < 8 || now - startedAt < 30 ? 2 : 6)
        guard now - lastPEX > every else { return }
        lastPEX = now
        // A relay node is the meeting place: it tells more of its peers each round.
        // Not to peers reached through a relay: the relay is already telling them who's about, and a list sent that
        // way would come out of someone's seat.
        let targets = linkedPeers.filter { !$0.isObserver && $0.relay == nil }.shuffled().prefix(card.role == .relay ? 24 : 6)
        for t in targets {
            let list = entries(for: t)
            if !list.isEmpty { sendLink(.peers, PeerEntry.encode(list).data, to: t.key) }
        }
    }

    /// A new link gets the peers we know nearest to it straight away, so a group knits together fast.
    func introduceNeighbours(to key: Data) {
        guard card.role != .observer, let t = peers[key], !t.isObserver else { return }
        let list = entries(for: t)
        if !list.isEmpty { sendLink(.peers, PeerEntry.encode(list).data, to: key) }
    }

    func noteVia(_ introducer: Data, for p: inout Peer) {
        p.via.removeAll { $0 == introducer }
        p.via.insert(introducer, at: 0)
        if p.via.count > 4 { p.via.removeLast() }
    }

    /// Peers we know of and aren't linked to, at most: in all, and from any one peer's lists. A peer list can name
    /// anyone, so no one peer can fill our memory (or our greetings) with names.
    var learnedCap: (total: Int, each: Int) { card.role == .peer ? (4096, 256) : (20_000, 4096) }

    /// Counts the peers we know of and aren't linked to, and who told us of each (once a second, from `chooseWanted`).
    func countLearned() {
        learned = (0, [:])
        for p in peers.values where !p.linked {
            learned.total += 1
            if let from = p.learnedFrom { learned.by[from, default: 0] += 1 }
        }
    }

    /// How long an observer remembers who a peer said it reaches, and the most it keeps for any one peer: a few crawl
    /// rounds' worth (a peer is asked every 15 s, or 45 s on a big network), and a bound on what one peer can make it hold.
    static let reachAge: Double = 150
    static let maxReaches = 64

    func receivePeers(_ payload: Data, from key: Data) {
        let now = clock()
        let fromLAN = peers[key]?.lan == true
        let list = PeerEntry.decode(payload)
        // An observer notes who the sender reaches (its answer to our crawl comes in up to four packets).
        if card.role == .observer, var sender = peers[key] {
            for e in list where e.key.count == 32 && e.key != identity.publicKey { sender.reaches[e.key] = now }
            sender.reaches = sender.reaches.filter { now - $0.value < Self.reachAge }
            if sender.reaches.count > Self.maxReaches {
                let keep = sender.reaches.sorted { $0.value > $1.value }.prefix(Self.maxReaches)
                sender.reaches = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
            peers[key] = sender
        }
        for e in list where e.key != identity.publicKey && e.key.count == 32 && !isBanned(e.key, now) {
            if peers[e.key] == nil {
                guard learned.total < learnedCap.total, learned.by[key, default: 0] < learnedCap.each else { continue }
                learned.total += 1
                learned.by[key, default: 0] += 1
            }
            var q = peers[e.key] ?? Peer(key: e.key, source: "pex", firstSeen: now, learnedFrom: key)
            noteVia(key, for: &q)
            if !q.linked {
                merge(e.endpoints, into: &q, fromLAN: fromLAN)
                q.channel = e.channel
                q.position = e.position
                q.relays = e.relays
            }
            peers[e.key] = q
        }
    }

    func answerGetPeers(_ key: Data) {
        guard defences.peerLists.take(key, now: clock()) else { return }
        let asker = peers[key]
        var list = linkedPeers.filter { $0.isDirect && $0.key != key && !$0.isObserver }.compactMap { entry(for: $0, to: asker) }
        var packets = 0
        while !list.isEmpty, packets < 4 {
            let (data, count) = PeerEntry.encode(list)
            guard count > 0 else { break }
            sendLink(.peers, data, to: key)
            list.removeFirst(count)
            packets += 1
        }
    }

    /// A monitor asks a few peers a second who they know, and so walks the whole network: each of its links every 15 s,
    /// or every 45 s once it has more than 500 (what comes back grows with the links, and a big network shouldn't
    /// swamp the monitor or its links).
    func crawl() {
        let linked = linkedPeers.filter { !$0.isObserver }.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        guard !linked.isEmpty else { return }
        let per = max(1, linked.count / (linked.count > 500 ? 45 : 15))
        for k in 0..<min(per, linked.count) { sendLink(.getPeers, Data(), to: linked[(crawlIndex + k) % linked.count].key) }
        crawlIndex = (crawlIndex + per) % linked.count
    }

    // MARK: Introductions

    /// A peer asks us to tell another (the 32-byte key) that it wants to link. We tell each how to reach the other;
    /// both then greet at the same moment, which is what gets two home routers to let each other in.
    func receiveIntroduce(_ payload: Data, from key: Data) {
        guard payload.count >= 32, let asker = peers[key], asker.isDirect, let target = peers[Data(payload.prefix(32))], target.isDirect,
              let askerEntry = entry(for: asker, to: target), let targetEntry = entry(for: target, to: asker) else { return }
        let now = clock()
        guard defences.introducePair.take(key + target.key, now: now), defences.introduceAsker.take(key, now: now),
              defences.introduceTarget.take(target.key, now: now) else { return }
        sendLink(.introduced, PeerEntry.encode([askerEntry]).data, to: target.key)
        sendLink(.peers, PeerEntry.encode([targetEntry]).data, to: key)
    }

    func receiveIntroduced(_ payload: Data, from key: Data) {
        let now = clock()
        for e in PeerEntry.decode(payload).prefix(1) where e.key != identity.publicKey && e.key.count == 32 && !isBanned(e.key, now) {
            guard defences.introducedKey.take(e.key, now: now) else { continue }
            if peers[e.key] == nil {
                guard learned.total < learnedCap.total, learned.by[key, default: 0] < learnedCap.each else { continue }
                learned.total += 1
                learned.by[key, default: 0] += 1
            }
            var q = peers[e.key] ?? Peer(key: e.key, source: "introduced", firstSeen: now, learnedFrom: key)
            noteVia(key, for: &q)
            // Also for a peer we're already linked to: it may have moved, and greeting its new address is what lets
            // its packets back in through our router.
            merge(e.endpoints, into: &q, fromLAN: peers[key]?.lan == true)
            if !q.linked {
                q.wanted = true
                q.nextTry = now + 1
                q.channel = e.channel
                q.position = e.position
            }
            peers[e.key] = q
            sendHello(toPeer: e.key)
        }
    }

    // MARK: Remembering

    /// What's worth keeping for next launch: DHT nodes that answered, and relay-capable peers at public addresses.
    func reportCache() {
        guard let onCache else { return }
        let dht = (dht4?.cacheableNodes() ?? []) + (dht6?.cacheableNodes() ?? [])
        let anchors = peers.values.filter { $0.isDirect && $0.relays && ($0.endpoint?.isGlobal ?? false) }
            .sorted { ($0.role == .relay ? 0 : 1, $0.rtt ?? 9) < ($1.role == .relay ? 0 : 1, $1.rtt ?? 9) }
            .prefix(24).compactMap(\.endpoint)
        guard !dht.isEmpty || !anchors.isEmpty else { return }
        // Keep last time's anchors when this run found none: one bad session shouldn't wipe the way back in.
        onCache(NetCache(dhtNodes: dht.isEmpty ? config.cache.dhtNodes : dht, anchors: anchors.isEmpty ? config.cache.anchors : Array(anchors)))
    }
}

/// Our own address as others say they see it: each reporter's latest word for each family (IPv4, IPv6), so that when our
/// address changes the old one isn't kept by everyone who ever saw it.
struct SeenAddresses {
    /// A report this much older than the newest one is forgotten (seconds). Measured against the newest, not the clock:
    /// a node nobody has greeted for a while still knows its address.
    static let forgetAfter: Double = 900
    /// The most reporters kept for a family; the one heard from longest ago goes first.
    static let most = 256

    private var reports: [Endpoint.Family: [Data: (ep: Endpoint, at: Double)]] = [:]
    /// How many reporters see us at each address.
    private(set) var counts: [Endpoint: Int] = [:]

    mutating func note(_ ep: Endpoint, by reporter: Data, now: Double) {
        remove(reporter, ep.family)
        let old = reports[ep.family] ?? [:]
        for (key, r) in old where now - r.at > Self.forgetAfter { remove(key, ep.family) }
        if old.count >= Self.most, reports[ep.family]?.count ?? 0 >= Self.most, let first = old.min(by: { $0.value.at < $1.value.at })?.key {
            remove(first, ep.family)
        }
        reports[ep.family, default: [:]][reporter] = (ep, now)
        counts[ep, default: 0] += 1
    }

    private mutating func remove(_ reporter: Data, _ family: Endpoint.Family) {
        guard let r = reports[family]?.removeValue(forKey: reporter) else { return }
        counts[r.ep, default: 1] -= 1
        if counts[r.ep] == 0 { counts[r.ep] = nil }
    }
}
