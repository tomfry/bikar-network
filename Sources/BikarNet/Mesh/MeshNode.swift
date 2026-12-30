import Foundation
import Synchronization

/// One node of the network: a UDP socket, ways of finding other nodes, links to the ones that matter, and two
/// things to do over those links: tell nearby peers where this one is, and spread signed messages to everyone.
///
/// The node knows nothing about what the app is. It deals in three ideas:
/// - a **channel** (a number: for Bikar, a map) and a **position** along it, which decide who counts as nearby;
/// - **presence**: the app's bytes saying what this peer is doing now, sent often to nearby peers and less often
///   to the rest;
/// - **items**: signed messages (`GossipItem`) that spread from peer to peer and, if marked durable, are kept
///   and handed on to peers who missed them.
///
/// The work is split across this type's extensions by concern: `+Links` (greeting peers and keeping links
/// alive), `+Discovery` (finding peers), `+Relay`, `+Presence`, `+Gossip`, `+Health`, and the ledger (`+Archive`,
/// `+ArchiveServer`, `+ArchiveClient`). Everything runs on one serial queue; the public methods may be called from
/// any thread.
public final class MeshNode: @unchecked Sendable {
    public let identity: Identity
    public let config: MeshConfig
    public let queue: DispatchQueue
    public var onEvent: (@Sendable (MeshEvent) -> Void)?
    /// Called now and then with what's worth remembering for the next launch.
    public var onCache: (@Sendable (NetCache) -> Void)?
    /// What the ledger has to tell the app (`ArchiveEvent`), on the node's queue.
    public var onArchive: (@Sendable (ArchiveEvent) -> Void)?

    let transport: PacketTransport
    let clock: @Sendable () -> Double
    let wall: @Sendable () -> Double
    /// Our half of a key exchange for greetings to addresses we can't yet put a name to. A peer we know gets one of
    /// its own for each link session (`Peer.exchange`).
    let exchange = LinkExchange()
    let linkSalt = UInt32.random(in: 1...UInt32.max)

    var card: NodeCard
    var running = false
    var startedAt: Double = 0
    var timer: DispatchSourceTimer?

    // Peers and links (+Links).
    var peers: [Data: Peer] = [:]
    /// The id on a link packet addressed to us, and who sends with it.
    var linkIndex: [UInt32: Data] = [:]
    /// The peers with a link, so that what's done for each link many times a second needn't look at every known peer.
    /// Kept by `setLinked` and `forget`.
    private(set) var linkedKeys: Set<Data> = []
    var lastWide: Double = -1e9
    /// Addresses being greeted before we know who's there.
    var probes: [Endpoint: Probe] = [:]
    /// The greetings we've sent lately: a WELCOME, or a cookie, must answer one of them from where it went.
    var hellos = HelloLog()
    var lastWanted: Double = 0
    /// Peers we know of but aren't linked to, in all and by who told us of them (counted afresh each second).
    var learned = (total: 0, by: [Data: Int]())

    // Finding peers (+Discovery).
    var dht4: MainlineDHT?
    var dht6: MainlineDHT?
    var lan: LocalDiscovery?
    var routers: [Endpoint] = []
    var lastLookup: [Data: Double] = [:]
    var lastLookups: Double = -1e9
    var lastPEX: Double = 0
    var lastCrawl: Double = 0
    var crawlIndex = 0
    var lastCache: Double = 0

    // Where we are (+Presence).
    var channel: UInt8 = 0
    var position: Float = 0
    var presence: Data?

    // Messages (+Gossip).
    var store = GossipStore()
    var lastReconcile: Double = 0
    var lastPrune: Double = 0

    // The ledger (+Archive).
    var archive = ArchiveRun()

    // Relaying (+Relay).
    /// As a relay: bytes a second to carry in all, the peers with a seat, and what's been refused.
    var relayBudget: Int
    var seats: [Data: RelaySeat] = [:]
    var relayStats = RelayStats()
    var lastRefusalSent: [Data: Double] = [:]
    var lastRelayAt: Double = -1e9
    /// As a peer that needs relays: our standing with each one.
    var leases: [Data: RelayLease] = [:]
    var lastRelayUpkeep: Double = 0
    /// The relayed peers nearest us, who get position updates at the fuller rate (worked out once a second).
    var nearRelayed: Set<Data> = []

    // Defences (+Guard).
    var defences = Defences()
    /// Tests only: greet as version 0.9.0 did (the card in every greeting, one key exchange for the whole run, and an
    /// empty profile taken as empty), to check that both versions still ride together.
    var actAsVersion09 = false
    /// Tests only: what `maintain` has looked through, so that its cost can be checked without a stopwatch.
    var work = (peers: 0, relayedScans: 0)
    /// Tests only: move a link on one packet from a new address, as versions before protocol 2.8 did.
    var movesUnproved = false

    // What the outside world looks like (+Health).
    /// Our address as peers report seeing it.
    var selfSeen = SeenAddresses()
    /// When we last sent to each address, to tell an answer from a packet that arrived unasked.
    var sentTo: [Endpoint: Double] = [:]
    /// When a greeting last arrived from an address we'd never sent to: the internet can reach us.
    var unsolicitedAt: Double?
    var everHeard = false
    /// This device's own addresses, asked of the system at most every few seconds (it's a system call, and
    /// greetings and address checks want the answer many times a second).
    var localCache: (at: Double, endpoints: [Endpoint]) = (-1e9, [])
    var counters = (bytesIn: 0, bytesOut: 0, packetsIn: 0, packetsOut: 0, relayed: 0)
    var rates = (bytesIn: 0, bytesOut: 0, packetsIn: 0, packetsOut: 0)
    var lastStats: Double = 0
    var lastSnapshot: Double = 0
    let snapshotBox = Mutex(MeshSnapshot())

    struct Probe {
        var attempts = 0
        var next: Double = 0
        var source = "seed"
    }

    /// Everything known about one peer.
    struct Peer {
        let key: Data
        var card: NodeCard?
        var relays = false
        /// Where it might be reached, best first.
        var candidates: [Endpoint] = []
        /// Other addresses its greetings gave for itself, before the link was made. Only its word: they join `candidates`
        /// once it's linked, so a stranger's greeting can't have us greet anyone else.
        var claimed: [Endpoint] = []
        /// Where it is reached: an address a genuine packet of its came from.
        var endpoint: Endpoint?
        /// It has shown, this session, that it receives what's sent to `endpoint` (see `heard`). Until then nothing goes
        /// there but pings and their answers.
        var endpointProved = false
        /// New addresses its packets have come from, each sent a random number to echo.
        var proving: [Endpoint: Challenge] = [:]
        /// The new link's welcome (our card, the peers near it) has gone.
        var welcomed = false
        /// The time on the newest greeting taken from it this session, by its own clock.
        var greetedAt: UInt64 = 0
        /// Linked peers who say they're linked to it: they can introduce us, and carry for us.
        var via: [Data] = []
        /// The peer carrying our packets to it now, if it isn't reached directly.
        var relay: Data?
        var failedRelays: Set<Data> = []

        // The link.
        var secret: LinkSecret?
        var theirExchange: Data?
        /// Our half of the key exchange for this link session: made fresh for each session, so a secret is never
        /// made twice and a recording of an old session can't be played into a new one.
        var exchange: LinkExchange?
        /// We've put `exchange` in a greeting to it: it may hold a secret made with it.
        var exchangeSent = false
        /// The public half of ours that `secret` was made with.
        var secretMine: Data?
        /// The id to put on link packets we send it.
        var theirLink: UInt32 = 0
        /// A newer greeting's secret, waiting for proof that it's really them (see `receiveHello`).
        var pending: (secret: LinkSecret, exchange: Data, link: UInt32, mine: Data)?
        var pendingAt: Double = -1e9
        var counter: UInt32 = 0
        var window = ReplayWindow()
        /// Both sides have proved themselves and packets flow.
        var linked = false
        /// When the link was made.
        var linkedAt: Double = 0
        var wanted = false
        var attempts = 0
        var nextTry: Double = 0
        var introduced = false
        var lastHeard: Double = 0
        var lastDirect: Double = -1e9
        /// When a packet last came straight from it over IPv6.
        var lastDirect6: Double = -1e9
        var lastSent: Double = 0
        var lastUpgradeTry: Double = 0
        var lastRepair: Double = 0
        var rtt: Double?
        var offset: Double?

        // Where it is.
        var channel: UInt8 = 0
        var position: Float = 0
        var presence: Data?
        var presenceAt: Double = 0
        var presenceCounter: UInt32 = 0
        var lastPresenceSent: Double = -1e9

        /// Where to resume a reply to this peer's summary if we hit the packet or bucket limit.
        var nextIDs: (channel: UInt8, bucket: UInt32, range: Int)?

        var source: String
        var lan = false
        var firstSeen: Double
        /// Who told us of it, when it came in a peer list: one peer can only add so many we never link to.
        var learnedFrom: Data?

        // Cards (see `MeshNode+Links`).
        /// It withholds its card from addresses it hasn't proved (greeting flag 16), so an empty profile from it
        /// means "unchanged". Versions before that flag send their card everywhere, and take an empty one as empty.
        var withholds = false
        /// What it holds of our card: true once a greeting with the card has gone to it.
        var cardSent = false
        var lastCardSent: Double = -1e9

        // The ledger (see `MeshNode+Archive`): it's an archive server (greeting flag 32), or sends its own records to
        // them (flag 64). Ledger link messages go only to peers with one or the other.
        var archives = false
        var ledgerClient = false

        /// The peers it says it reaches directly (its answers to our crawl), and when it last said so. Only an observer
        /// keeps these, for a map of who's linked to whom (`MeshPeer.reaches`); a rider's node keeps nothing.
        var reaches: [Data: Double] = [:]

        var role: NodeRole { card?.role ?? .peer }
        var isObserver: Bool { role == .observer }
        /// Linked, and reached at an address of its own (not through a relay) that it has proved.
        var isDirect: Bool { linked && relay == nil && endpoint != nil && endpointProved }
        /// Linked, with a way to send it things: a proved address, or a relay.
        var isReached: Bool { linked && (relay != nil || (endpoint != nil && endpointProved)) }
        /// `ep` is where the link is, and proved.
        func isProved(at ep: Endpoint) -> Bool { linked && endpointProved && endpoint == ep }
    }

    /// A random number sent to an address a linked peer's packets have started coming from.
    struct Challenge {
        var nonce = UInt64.random(in: 1...UInt64.max)
        var tries = 0
        var sentAt: Double = -1e9
    }

    /// `transport` and the clocks are for simulations; the app leaves them out and gets a real socket and real time.
    public init(identity: Identity, card: NodeCard, config: MeshConfig, transport: PacketTransport? = nil, queue: DispatchQueue? = nil,
                clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
                wall: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) throws {
        self.identity = identity
        self.card = card
        self.config = config
        relayBudget = config.relayBudget
        let q = queue ?? DispatchQueue(label: "bikarnet.node", qos: .userInitiated)
        self.queue = q
        self.clock = clock
        self.wall = wall
        self.transport = try transport ?? UDPSocket(port: config.port, queue: q)
    }

    public var port: UInt16 { transport.port }

    // MARK: Control (any thread)

    public func start() { queue.async { self.startOnQueue() } }

    public func stop() {
        queue.sync {
            guard running else { return }
            for p in peers.values where p.linked { sendLink(.bye, Data(), to: p.key) }
            running = false
            archiveStop()
            timer?.cancel()
            timer = nil
            lan?.stop()
            lan = nil
            transport.close()
            snapshotBox.withLock {
                $0.running = false
                $0.health.state = .stopped
            }
        }
        // The port is free when this returns (its socket closes on the queue): a node started next may want it.
        transport.waitUntilClosed()
    }

    /// A new card (a rename, say) goes to every linked peer straight away.
    public func updateCard(_ c: NodeCard) {
        queue.async {
            self.card = c
            for p in self.peers.values where p.linked { self.sendCard(to: p.key, force: true) }
        }
    }

    /// Where this peer is and what it's doing (nil: nowhere). `presence` is sent to linked peers at rates set by
    /// how near they are (see `+Presence`).
    public func setLocal(channel: UInt8, position: Float, presence: Data?) {
        queue.async {
            let changed = channel != self.channel
            self.channel = presence == nil ? 0 : channel
            self.position = position
            self.presence = presence
            if changed { self.lastLookup = [:] }
        }
    }

    /// Sends a message to the network. See `GossipItem.Scope` for how far it goes and whether it's kept.
    public func publish(topic: UInt8, body: Data, scope: GossipItem.Scope = [], to: Data? = nil) {
        queue.async { self.originate(GossipItem(topic: topic, scope: scope, channel: self.channel, to: to, body: body)) }
    }

    /// Publishes an item this node signed itself a moment ago (`record`'s signed record, say) as `publish` publishes
    /// one it signs now: kept in the store if its topic is durable, and flooded. So a ledger record that's also
    /// gossip (a race result) is one signature, not two. Anything that isn't an item signed by this node is ignored.
    public func publish(signed raw: Data) { queue.async { self.originate(signed: raw) } }

    /// Hands a signed message someone else wrote (kept from an `item` event) to one peer, or to everyone linked
    /// on this channel (everyone linked, for a topic that goes everywhere). With `hops` above 0 (at most 3) it's passed on
    /// that many times more, as a new item is: for a message signed earlier, offline, and sent now for the first time.
    public func forward(_ raw: Data, to key: Data? = nil, hops: UInt8 = 0) { queue.async { self.forwardOnQueue(raw, to: key, hops: hops) } }

    /// Changes how much this node carries for others (bytes a second). Fewer seats than peers carried: the extra
    /// ones lose theirs when they next ask to keep them.
    public func setRelayBudget(_ bytesPerSecond: Int) { queue.async { self.relayBudget = max(bytesPerSecond, 0) } }

    /// Greets these addresses as if they'd been seeds.
    public func connect(to endpoints: [Endpoint]) { queue.async { self.found(endpoints, source: "seed") } }

    public func snapshot() -> MeshSnapshot { snapshotBox.withLock { $0 } }

    /// Drives the node by hand (simulations); call on `queue`.
    public func tick() { tickOnQueue() }

    // MARK: Lifecycle

    private func startOnQueue() {
        guard !running else { return }
        running = true
        startedAt = clock()
        store = GossipStore()
        // A relay node or monitor holds every map's messages, and meets far more strangers.
        store.maxEntries = card.role == .peer ? 5_000 : 50_000
        store.maxBytes = card.role == .peer ? 4_000_000 : 40_000_000
        defences.configure(busy: card.role != .peer, now: startedAt)
        archiveStart()
        transport.setHandler { [weak self] data, ep in self?.receive(data, from: ep) }
        transport.setReachHandler { [weak self] reach in self?.reachChanged(reach) }
        transport.start()
        startDiscovery()
        if config.autoTick {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(10))
            t.setEventHandler { [weak self] in self?.tickOnQueue() }
            t.resume()
            timer = t
        }
    }

    private func tickOnQueue() {
        guard running else { return }
        let now = clock()
        dht4?.tick()
        dht6?.tick()
        lookups(now)
        tryProbes(now)
        if now - lastWanted > 1 { lastWanted = now; chooseWanted(now) }
        maintain(now)
        fanOut(now)
        exchangePeersIfDue(now)
        if card.role == .observer, now - lastCrawl > 1 { lastCrawl = now; crawl() }
        if now - lastRelayUpkeep > 2 { lastRelayUpkeep = now; relayUpkeep(now) }
        defenceUpkeep(now)
        if now - lastReconcile > 3 { lastReconcile = now; reconcile() }
        archiveTick(now)
        if now - lastPrune > 30 {
            lastPrune = now
            store.prune(now: wall())
            hellos.prune(now: now)
            sentTo = sentTo.filter { now - $0.value < 120 }
        }
        if now - lastStats >= 1 {
            let span = max(now - lastStats, 1)
            rates = (Int(Double(counters.bytesIn) / span), Int(Double(counters.bytesOut) / span),
                     Int(Double(counters.packetsIn) / span), Int(Double(counters.packetsOut) / span))
            counters.bytesIn = 0; counters.bytesOut = 0; counters.packetsIn = 0; counters.packetsOut = 0
            lastStats = now
        }
        if now - lastSnapshot > 0.2 { lastSnapshot = now; publishSnapshot(now) }
        if now - lastCache > 120, now - startedAt > 30 { lastCache = now; reportCache() }
    }

    // MARK: Sending

    func raw(_ data: Data, to ep: Endpoint) {
        counters.bytesOut += data.count
        counters.packetsOut += 1
        sentTo[ep] = clock()
        transport.send(data, to: ep)
    }

    func sealSigned(_ kind: Wire.SignedKind, _ payload: Data) -> Data {
        Wire.seal(kind, payload: payload, identity: identity, time: wallMs)
    }

    /// The wall clock in milliseconds since 1970, as packets carry it. A clock that reads before 1970 (or isn't a number)
    /// gives 0 rather than stopping the app.
    var wallMs: UInt64 {
        let w = wall()
        return w.isFinite && w > 0 ? UInt64(min(w, 1e15) * 1000) : 0
    }

    /// Sends a link packet to a peer we share a secret with: straight to its address, or through its relay.
    /// False if there's no way to send it: none known, or only an address the peer hasn't proved it's at (`heard`).
    @discardableResult
    func sendLink(_ kind: Wire.LinkKind, _ payload: Data, to key: Data) -> Bool {
        guard var p = peers[key], let secret = p.secret else { return false }
        if p.relay == nil, !p.endpointProved, kind != .bye { return false }
        p.counter &+= 1
        let packet = Wire.seal(kind, payload: payload, link: p.theirLink, counter: p.counter, secret: secret)
        p.lastSent = clock()
        peers[key] = p
        return route(packet, to: p)
    }

    /// Gets a ready-made packet to a peer: direct if we know where it is, otherwise wrapped for its relay.
    @discardableResult
    func route(_ packet: Data, to p: Peer) -> Bool {
        if p.relay == nil, let ep = p.endpoint {
            raw(packet, to: ep)
            return true
        }
        if let r = p.relay { return sendViaRelay(packet, target: p.key, relay: r) }
        return false
    }

    /// Sends a ping, or an answer to one, to an address of a peer's that may not be proved: a few dozen bytes, and only so
    /// many a second to any one address (`Defences.pathPackets`).
    func sendPath(_ kind: Wire.LinkKind, _ payload: Data, to key: Data, at ep: Endpoint) {
        guard var p = peers[key], let secret = p.secret, defences.pathPackets.take(ep, now: clock()) else { return }
        p.counter &+= 1
        p.lastSent = clock()
        peers[key] = p
        raw(Wire.seal(kind, payload: payload, link: p.theirLink, counter: p.counter, secret: secret), to: ep)
    }

    // MARK: Receiving

    private func receive(_ data: Data, from ep: Endpoint) {
        counters.bytesIn += data.count
        counters.packetsIn += 1
        if !ep.isPrivate { everHeard = true }
        if MainlineDHT.isDHT(data) {
            if dht4?.handle(data, from: ep) == true || dht6?.handle(data, from: ep) == true { return }
            return
        }
        if Wire.isCookie(data) {
            receiveCookie(data, from: ep)
            return
        }
        dispatch(data, from: ep, relayedBy: nil)
    }

    /// One of our packets, however it arrived: straight from `ep`, or unwrapped from a relay's packet.
    func dispatch(_ data: Data, from ep: Endpoint, relayedBy: Data?) {
        if Wire.isLink(data) {
            guard let frame = Wire.frame(data) else { return }
            receiveLink(frame, from: ep, relayedBy: relayedBy)
        } else if Wire.isSigned(data) {
            // Items only travel inside link packets, from a peer we know. Greetings pass the cheap checks (and maybe
            // prove their address with a cookie) before their signature is checked (`+Guard`).
            guard data.count <= Handshake.maxPacket, let env = Wire.peek(data), env.sender != identity.publicKey, env.kind != .item,
                  let h = Handshake(env.payload), admitGreeting(env, h, from: ep, relayedBy: relayedBy, size: data.count),
                  Wire.verify(env), chargeGreeting(env) else { return }
            if env.kind == .hello { receiveHello(env, h, from: ep, relayedBy: relayedBy) } else { receiveWelcome(env, h, from: ep, relayedBy: relayedBy) }
        }
    }

    /// A genuine link packet from a linked peer, by kind.
    func handleLink(_ kind: Wire.LinkKind, payload: Data, counter: UInt32, from key: Data, endpoint ep: Endpoint, relayedBy: Data?) {
        switch kind {
        case .ping:
            var w = ByteWriter(capacity: 16)
            w.bytes(payload.prefix(8))
            w.u64(wallMs)
            // Answered where it came from: it may be asking whether we're there.
            if relayedBy == nil, peers[key].map({ !$0.isProved(at: ep) || $0.relay != nil }) ?? false, !movesUnproved {
                sendPath(.pong, w.data, to: key, at: ep)
            } else {
                sendLink(.pong, w.data, to: key)
            }
        case .pong:
            guard payload.count >= 16 else { return }
            if proves(payload.readBE(UInt64.self, at: 0), key) { return }
            noteTiming(key, echo: payload.readBE(UInt64.self, at: 0), theirTime: payload.readBE(UInt64.self, at: 8))
        case .presence: receivePresence(payload, counter: counter, from: key)
        case .peers: receivePeers(payload, from: key)
        case .getPeers: answerGetPeers(key)
        case .introduce: receiveIntroduce(payload, from: key)
        case .introduced: receiveIntroduced(payload, from: key)
        case .relay: receiveRelay(payload, from: key, relayedBy: relayedBy)
        case .relayed: receiveRelayed(payload, from: key, endpoint: ep, relayedBy: relayedBy)
        case .relayFailed: receiveRelayFailed(payload, from: key)
        case .relayRequest: receiveRelayRequest(from: key)
        case .relayGrant: receiveRelayGrant(payload, from: key)
        case .relayDenied: receiveRelayDenied(from: key)
        case .gossip: receiveGossip(payload, from: key)
        case .summary: receiveSummary(payload, from: key)
        case .ids: receiveIDs(payload, from: key)
        case .want: receiveWant(payload, from: key)
        case .bye: unlink(key, wanted: false)
        case .ledgerOffer, .ledgerWant, .ledgerRecords, .ledgerAck, .ledgerDigests, .ledgerEntries, .ledgerBusy:
            receiveLedger(kind, payload, from: key)
        }
    }

    // MARK: Small things shared by the extensions

    var linkedPeers: [Peer] { linkedKeys.compactMap { peers[$0] } }

    /// Notes that a peer's link was made, or ended.
    func setLinked(_ key: Data, _ linked: Bool) {
        if linked { linkedKeys.insert(key) } else { linkedKeys.remove(key) }
    }

    /// Forgets a peer altogether.
    func forget(_ key: Data) {
        releaseLinkID(of: key)
        linkedKeys.remove(key)
        peers[key] = nil
    }

    /// Distance along the channel between us and a peer at `position`, the short way round on a loop.
    func gap(to position: Float) -> Float {
        guard channel > 0 else { return .infinity }
        let d = abs(self.position - position)
        guard let loop = config.loopLength(channel), loop > 0 else { return d }
        let m = d.truncatingRemainder(dividingBy: loop)
        return min(m, loop - m)
    }

    func isNear(_ p: Peer, within metres: Float = 600) -> Bool {
        channel > 0 && p.channel == channel && gap(to: p.position) < metres
    }

    /// Whether this node carries packets for others (see `MeshConfig.relays`).
    var willRelay: Bool {
        if card.role == .observer { return false }
        return config.relays ?? (card.role == .relay || !transport.reach.expensive)
    }
}
