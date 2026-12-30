import Foundation

/// How a node is set up.
public struct MeshConfig: Sendable {
    /// The network to join. Nodes on different networks ignore each other, so a test network never meets the real one.
    public var network: String
    /// The UDP port to use (0 lets the system choose).
    public var port: UInt16 = 0
    /// Find peers through BitTorrent's Mainline DHT.
    public var useDHT = true
    /// Find peers on the local network with Bonjour (`localService` is the service type, such as "_bikar._udp").
    public var useLAN = true
    public var localService = "_bikar._udp"
    /// How many links to keep. Twice as many are allowed with peers close by on the node's own channel. A relay node
    /// holds no more than this (and its few observers on top).
    public var maxLinks = 40
    /// Addresses to greet at the start (other nodes known to be there).
    public var seeds: [Endpoint] = []
    /// The same by name ("seed.example.org:6881"), looked up when the node starts.
    public var seedHosts: [String] = []
    /// DHT routers to ask as well as the public ones built in (`MainlineDHT.routers`), by name ("host:port").
    public var routerHosts: [String] = []
    /// What the node remembered from last time (`MeshNode.onCache`).
    public var cache = NetCache()
    /// Whether to carry packets for peers that can't link directly. Nil decides by itself: yes for a relay node,
    /// and for anyone the internet can reach who isn't on mobile data.
    public var relays: Bool?
    /// Bytes a second this node will carry for others, in all. It can be changed while running (`setRelayBudget`).
    public var relayBudget = 32_000
    /// Bytes a second each peer carried may use. The budget divided by this is how many peers the node carries at
    /// once ("seats"): the rest are told there's no room, so the ones with a seat get a ride that works.
    public var relayAllowance = 8_000
    /// How many links this node will hold through relays. A peer on a strict network reaches nearly everyone that
    /// way, and each such link costs a relay: the nearest are kept.
    public var maxRelayedLinks = 16
    /// How many relay-capable peers to stay linked to, wherever they are: the way out when a direct link fails.
    public var anchors = 2
    /// The length of a channel that's a loop (by channel number), so "near" works across the join.
    public var loopLength: @Sendable (UInt8) -> Float? = { _ in nil }
    /// Run from a timer (true), or have the caller call `tick()` (simulations).
    public var autoTick = true
    /// Proof of work required of peers' identities.
    public var powBits = Identity.powBits
    /// Observers (monitors) linked at once. They link to everyone and never ride, so they get a small cap of their
    /// own rather than the riders' (four times as many on a relay node).
    public var maxObservers = 4
    /// The largest presence taken from a peer, in bytes (Bikar's is about 40): one is kept for every link, so a bigger
    /// one is dropped.
    public var maxPresence = 256
    /// What each topic of item may claim (see `TopicRule`). The default lets every topic go everywhere and be kept,
    /// with bodies up to 1 KB; an app narrows it to what its own topics use.
    public var topicRule: @Sendable (UInt8) -> TopicRule = { _ in TopicRule(scope: [.everywhere, .durable]) }
    /// The ledger (docs/ledger.md): which topics are records and what each is about, and the budgets. Nil for a node
    /// that keeps no ledger and sends no records (it never hears the ledger's link messages either).
    public var archive: ArchivePolicy?
    /// An archive server: keeps every valid record it's offered or hears, copies other archive servers', and answers
    /// requests for them (greeting flag 32). Off, a node with `archive` is a device: it keeps its own records in an
    /// outbox and offers them to archive servers (flag 64). Needs `archive`.
    public var archives = false
    /// The archive servers this one trusts, by their 32-byte keys: only they may fill as many slots a day as
    /// `ArchiveLimits.newPerServerDay`. Any peer can say it's an archive server (it's only a flag), so one that isn't
    /// here is still copied from, as far as a device's day goes (`newPerSiteDay`).
    public var archivePeers: Set<Data> = []
    /// Where the ledger (or the outbox) is kept: a folder for each network is made inside it. Nil keeps it in memory
    /// only (a test, or a node that starts afresh each time).
    public var archiveDirectory: URL?

    public init(network: String) { self.network = network }
}

/// What items of one topic may ask of the network. An item's scope is the writer's claim, and anyone can write
/// any item, so a node honours `everywhere` and `durable` only where the topic's rule allows them (an item that
/// claims more is still delivered and passed on, as if it hadn't), and drops a body bigger than the rule's.
public struct TopicRule: Sendable, Equatable {
    public var scope: GossipItem.Scope
    /// The largest body, in bytes.
    public var maxBody: Int
    /// Many peers sign and send the same body (a list everyone hands on): only the newest item with it is kept.
    public var oneCopy: Bool
    /// The app's check of an item's body and its age (seconds since it was signed, by our clock), made once its
    /// signature has been: an item that fails is dropped, not delivered, kept or passed on. The link it came by isn't
    /// blamed (another version may not check). Nil takes everything.
    public var accepts: (@Sendable (_ body: Data, _ age: Double) -> Bool)?

    public static let defaultMaxBody = 1024

    public init(scope: GossipItem.Scope, maxBody: Int = TopicRule.defaultMaxBody, oneCopy: Bool = false,
                accepts: (@Sendable (_ body: Data, _ age: Double) -> Bool)? = nil) {
        self.scope = scope
        self.maxBody = maxBody
        self.oneCopy = oneCopy
        self.accepts = accepts
    }

    /// Whether two rules allow the same things (`accepts` is code, which can't be compared).
    public static func == (a: TopicRule, b: TopicRule) -> Bool { a.scope == b.scope && a.maxBody == b.maxBody && a.oneCopy == b.oneCopy }
}

/// What a node learns that's worth keeping for next time: starting from these is faster than starting from nothing,
/// and doesn't depend on the DHT's public routers being reachable.
public struct NetCache: Sendable, Codable, Equatable {
    /// DHT nodes that answered.
    public var dhtNodes: [Endpoint] = []
    /// Peers that relay and that the internet can reach.
    public var anchors: [Endpoint] = []

    public init(dhtNodes: [Endpoint] = [], anchors: [Endpoint] = []) {
        self.dhtNodes = dhtNodes
        self.anchors = anchors
    }
}

public enum MeshEvent: Sendable {
    /// A peer linked, or its link ended.
    case joined(Data)
    case left(Data)
    /// A message arrived (once only, however many peers passed it on). `raw` is the whole signed packet, for
    /// keeping as proof or handing on later (`MeshNode.forward`).
    case item(from: Data, item: GossipItem, time: UInt64, raw: Data)
}

/// What a node knows of one peer.
public struct MeshPeer: Sendable, Identifiable {
    public var id: Data { key }
    public var key: Data
    public var card: NodeCard?
    /// The app's bytes from the peer's latest position update, and how old they are in seconds.
    public var presence: Data?
    public var presenceAge: Double
    public var channel: UInt8
    public var position: Float
    public var linked: Bool
    /// Seconds since the link was made (0 if not linked).
    public var linkedFor: Double
    public var viaRelay: Bool
    /// The peer carrying its packets, if it's reached through one.
    public var relay: Data?
    public var onLAN: Bool
    public var relays: Bool
    public var endpoint: Endpoint?
    /// Round trip, seconds.
    public var rtt: Double?
    /// Their clock minus ours, seconds.
    public var clockOffset: Double?
    public var lastHeardAge: Double
    /// How the node came to know of the peer: "dht", "lan", "pex", "inbound", "relay", "seed", "introduced".
    public var source: String
    /// It's an archive server: it keeps the ledger (docs/ledger.md).
    public var archives = false
    /// The peers it says it reaches directly, as an observer's crawl last heard (empty on any other node): who's linked
    /// to whom, for a map of the network.
    public var reaches: [Data] = []
}

/// The kind of address translation between this node and the IPv4 internet, as far as peers' reports show.
public enum NATKind: String, Sendable, Codable {
    /// Not enough peers have reported yet.
    case unknown
    /// The internet can reach this node unasked: nothing in the way (or a port has been opened).
    case open
    /// Every peer sees the same address: links can be made by both sides sending at once.
    case easy
    /// Different peers see different ports: direct links mostly fail, and traffic goes through relays.
    case strict
}

/// How the node is getting on, for telling the user (and the developer) what's wrong when something is.
public struct NetHealth: Sendable, Equatable {
    public enum State: String, Sendable, Codable {
        case stopped
        /// Just started: too soon to say.
        case starting
        /// The device has no network.
        case offline
        /// There's a network, but nothing has come back from anyone: it's blocking this kind of traffic.
        case blocked
        /// The internet answers, and there are no linked peers yet.
        case searching
        case connected
    }

    public var state: State = .stopped
    public var nat: NATKind = .unknown
    public var ipv4 = false
    public var ipv6 = false
    /// IPv4 is being reached through an IPv6-only network's gateway.
    public var gateway = false
    public var directLinks = 0
    public var relayedLinks = 0
    /// Linked peers that would relay for this node.
    public var anchors = 0
    /// The DHT has answered.
    public var dht = false
    /// This node is relaying for others.
    public var relaying = false
    /// This node needs a relay to reach riders, and every relay it has asked is full.
    public var noRelayFree = false

    public init() {}
}

/// A picture of the node, taken a few times a second.
public struct MeshSnapshot: Sendable {
    public var peers: [MeshPeer] = []
    /// This node's address as peers see it (IPv4, then IPv6, when known).
    public var publicEndpoints: [Endpoint] = []
    public var localPort: UInt16 = 0
    public var dht = MainlineDHT.Stats()
    public var dht6 = MainlineDHT.Stats()
    public var dhtEnabled = false
    /// Addresses being greeted that haven't answered yet.
    public var probes = 0
    public var linked = 0
    public var bytesInPerSec = 0
    public var bytesOutPerSec = 0
    public var packetsInPerSec = 0
    public var packetsOutPerSec = 0
    public var relayedBytes = 0
    /// Durable messages held for peers that missed them.
    public var itemsHeld = 0
    /// This node as a relay: its seats, and how many are taken.
    public var relay = RelayStats()
    /// What the defences have turned away (`MeshNode+Guard`).
    public var defence = DefenceStats()
    /// The ledger: what's kept, waiting and moving (`MeshNode+Archive`).
    public var archive = ArchiveStatus()
    /// Add to this device's clock to get the network's: the median of linked peers' clocks and our own.
    public var clockOffset: Double = 0
    public var running = false
    public var network = ""
    public var health = NetHealth()

    public init() {}
    public var publicEndpoint: Endpoint? { publicEndpoints.first }
}
