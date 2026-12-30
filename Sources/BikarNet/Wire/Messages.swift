import Foundation

/// What a node is on the network.
public enum NodeRole: UInt8, Sendable, Codable {
    /// An ordinary participant: it has a position, and links to the peers near it.
    case peer = 0
    /// It watches (a monitor): it links to everyone it can, is never counted or shown as a participant, and
    /// nobody relays through it.
    case observer = 1
    /// A volunteer's always-on node: it has no position, links to anyone, and relays for those who can't link
    /// directly.
    case relay = 2
}

/// Who a node is, as it greets others. `profile` is the app's own description of the participant (a name, a
/// jersey); the network carries it and never looks inside.
public struct NodeCard: Sendable, Equatable {
    public var role: NodeRole
    /// The network this node is on. Nodes on different networks ignore each other.
    public var network: String
    /// The app and its version, for the curious ("bikar/1.1").
    public var app: String
    /// The proof-of-work nonce for the node's key (`Identity`).
    public var pow: UInt64
    public var profile: Data

    public init(role: NodeRole, network: String, app: String, pow: UInt64, profile: Data = Data()) {
        self.role = role
        self.network = network
        self.app = app
        self.pow = pow
        self.profile = profile
    }
}

/// A greeting: the payload of HELLO and of WELCOME.
struct Handshake: Sendable, Equatable {
    var card: NodeCard
    /// The sender's half of the key exchange (`LinkExchange.publicKey`).
    var exchange: Data
    /// A number the sender picked for this run. With the two peers' keys it gives the id to put on link packets
    /// addressed to the sender (`Handshake.linkID`), so each peer can tell whose packet it's holding without
    /// a 32-byte key in every one.
    var linkSalt: UInt32
    var channel: UInt8
    var position: Float?
    /// The sender will carry packets for peers that can't link directly.
    var relays: Bool
    /// Addresses the sender might be reached on: its own (IPv6, or a public IPv4) and the one others say they see.
    var addresses: [Endpoint]
    /// WELCOME only: the HELLO's time, sent back (which proves the WELCOME answers that HELLO), and the address
    /// the HELLO came from as the sender saw it.
    var echo: UInt64 = 0
    var seen: Endpoint?
    /// HELLO only: the cookie the receiver gave us, proving we're at the address we greet from (`Wire.cookie`).
    var cookie: Data?
    /// The sender's profile is withheld (flag 16): it goes only to a peer whose link is proved, so a greeting to an
    /// address that hasn't proved itself carries none. The receiver keeps whatever profile it already holds.
    /// Versions before this flag ignore it, and see an empty profile until the card comes over the proved link.
    var withheld = false
    /// The sender is an archive server (flag 32): it keeps the ledger and understands its link messages
    /// (`ArchiveWire`). Versions before protocol 2.6 ignore the flag, and are never sent those messages.
    var archives = false
    /// The sender keeps no ledger but sends its own records to archive servers, and understands the answers (flag 64).
    var ledgerClient = false

    /// The largest profile a greeting may carry (a Bikar card is a few hundred bytes): bigger ones are refused.
    static let maxProfile = 1024
    /// The largest packet a greeting may come in: a full one with the largest profile and its padding fits.
    static let maxPacket = 2048

    func encoded() -> Data {
        var w = ByteWriter(capacity: 160 + card.profile.count)
        w.u8(card.role.rawValue)
        w.u64(card.pow)
        w.string(card.network)
        w.string(card.app)
        w.bytes(exchange.count == 32 ? exchange : Data(count: 32))
        w.u32(linkSalt)
        w.u8(channel)
        w.u8((position != nil ? 1 : 0) | (relays ? 2 : 0) | (seen != nil ? 4 : 0) | (cookie != nil ? 8 : 0) | (withheld ? 16 : 0)
            | (archives ? 32 : 0) | (ledgerClient ? 64 : 0))
        w.float(position ?? 0)
        w.u8(UInt8(min(addresses.count, 4)))
        for ep in addresses.prefix(4) { ep.write(to: &w) }
        w.u64(echo)
        seen?.write(to: &w)
        w.blob(withheld ? Data() : card.profile)
        if let cookie { w.bytes(cookie.prefix(Wire.cookieSize)) }
        // Anything after this is padding, ignored.
        return w.data
    }

    init(card: NodeCard, exchange: Data, linkSalt: UInt32, channel: UInt8, position: Float?, relays: Bool, addresses: [Endpoint],
         echo: UInt64 = 0, seen: Endpoint? = nil) {
        self.card = card
        self.exchange = exchange
        self.linkSalt = linkSalt
        self.channel = channel
        self.position = position
        self.relays = relays
        self.addresses = addresses
        self.echo = echo
        self.seen = seen
    }

    /// The id on link packets from `sender` to `receiver`, where `salt` is the receiver's.
    static func linkID(salt: UInt32, receiver: Data, sender: Data) -> UInt32 {
        var d = Data(capacity: 68)
        d.appendBE(salt)
        d.append(receiver)
        d.append(sender)
        return d.sha256().readBE(UInt32.self, at: 0)
    }

    init?(_ data: Data) {
        var r = ByteReader(data)
        guard let roleByte = r.u8(), let role = NodeRole(rawValue: roleByte), let pow = r.u64(), let network = r.string(),
              let app = r.string(), let exchange = r.bytes(32), let link = r.u32(), let channel = r.u8(), let flags = r.u8(),
              let position = r.float(), let count = r.u8(), count <= 4 else { return nil }
        var addresses: [Endpoint] = []
        for _ in 0..<count {
            guard let ep = Endpoint(from: &r) else { return nil }
            addresses.append(ep)
        }
        guard let echo = r.u64() else { return nil }
        var seen: Endpoint?
        if flags & 4 != 0 {
            guard let ep = Endpoint(from: &r) else { return nil }
            seen = ep
        }
        guard let profile = r.blob() else { return nil }
        var cookie: Data?
        if flags & 8 != 0 {
            guard let c = r.bytes(Wire.cookieSize) else { return nil }
            cookie = c
        }
        self.init(card: NodeCard(role: role, network: network, app: app, pow: pow, profile: profile), exchange: exchange, linkSalt: link,
                  channel: channel, position: flags & 1 != 0 ? position : nil, relays: flags & 2 != 0,
                  addresses: addresses.filter(\.isUsable), echo: echo, seen: seen)
        self.cookie = cookie
        withheld = flags & 16 != 0
        archives = flags & 32 != 0
        ledgerClient = flags & 64 != 0
    }
}

/// One peer the sender is linked to, shared so others can find it ("peer exchange").
public struct PeerEntry: Sendable, Equatable {
    public var key: Data
    public var role: NodeRole
    /// It will relay for peers that can't link directly.
    public var relays: Bool
    public var channel: UInt8
    public var position: Float
    /// Where it might be reached, best first (at most three).
    public var endpoints: [Endpoint]

    public init(key: Data, role: NodeRole = .peer, relays: Bool = false, channel: UInt8, position: Float, endpoints: [Endpoint]) {
        self.key = key
        self.role = role
        self.relays = relays
        self.channel = channel
        self.position = position
        self.endpoints = endpoints
    }

    func write(to w: inout ByteWriter) {
        w.bytes(key)
        w.u8(role.rawValue | (relays ? 0x80 : 0))
        w.u8(channel)
        w.float(position)
        w.u8(UInt8(min(endpoints.count, 3)))
        for ep in endpoints.prefix(3) { ep.write(to: &w) }
    }

    init?(from r: inout ByteReader) {
        guard let key = r.bytes(32), let flags = r.u8(), let role = NodeRole(rawValue: flags & 0x7F), let channel = r.u8(),
              let position = r.float(), let count = r.u8(), count <= 3 else { return nil }
        var endpoints: [Endpoint] = []
        for _ in 0..<count {
            guard let ep = Endpoint(from: &r) else { return nil }
            if ep.isUsable { endpoints.append(ep) }
        }
        self.init(key: key, role: role, relays: flags & 0x80 != 0, channel: channel, position: position, endpoints: endpoints)
    }

    /// As many entries as fit in one packet, and how many that was.
    public static func encode(_ list: some Sequence<PeerEntry>, limit: Int = Wire.maxPacket - 64) -> (data: Data, count: Int) {
        var w = ByteWriter(capacity: 512)
        w.u8(0)
        var count = 0
        for e in list where count < 255 {
            var one = ByteWriter(capacity: 64)
            e.write(to: &one)
            if w.data.count + one.data.count > limit { break }
            w.bytes(one.data)
            count += 1
        }
        var data = w.data
        data[data.startIndex] = UInt8(count)
        return (data, count)
    }

    public static func decode(_ data: Data) -> [PeerEntry] {
        var r = ByteReader(data)
        guard let n = r.u8() else { return [] }
        var out: [PeerEntry] = []
        for _ in 0..<n {
            guard let e = PeerEntry(from: &r) else { break }
            out.append(e)
        }
        return out
    }
}

/// A message for the network: signed by whoever wrote it and passed from peer to peer, so anyone can check it
/// came from them, whoever handed it over. The app gives each kind of message a `topic` number.
public struct GossipItem: Sendable, Equatable {
    public struct Scope: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// Goes to every channel, not only the writer's.
        public static let everywhere = Scope(rawValue: 1)
        /// Kept for a while by everyone who receives it, and handed to peers who missed it (`GossipStore`). For
        /// messages that must arrive: a race's results. Without it, a message is passed on once and forgotten.
        public static let durable = Scope(rawValue: 4)
    }

    public var topic: UInt8
    public var scope: Scope
    /// The writer's channel when it was written.
    public var channel: UInt8
    /// Meant for one peer only (it's still carried by others to reach them).
    public var to: Data?
    public var body: Data

    public init(topic: UInt8, scope: Scope = [], channel: UInt8, to: Data? = nil, body: Data) {
        self.topic = topic
        self.scope = scope
        self.channel = channel
        self.to = to
        self.body = body
    }

    func encoded() -> Data {
        var w = ByteWriter(capacity: 8 + body.count + (to == nil ? 0 : 32))
        w.u8(topic)
        w.u8(scope.rawValue | (to != nil ? 2 : 0))
        w.u8(channel)
        if let to { w.bytes(to.count == 32 ? to : Data(count: 32)) }
        w.bytes(body)
        return w.data
    }

    init?(_ data: Data) {
        var r = ByteReader(data)
        guard let topic = r.u8(), let flags = r.u8(), let channel = r.u8() else { return nil }
        var to: Data?
        if flags & 2 != 0 {
            guard let key = r.bytes(32) else { return nil }
            to = key
        }
        self.init(topic: topic, scope: Scope(rawValue: flags & ~2), channel: channel, to: to, body: r.rest())
    }

    /// An item as it travels (`MeshNode.sign`), opened and checked: who wrote it, when they signed it (milliseconds since
    /// 1970) and the item, if the signature is the writer's. For an item kept and checked again later, away from the
    /// node that received it (a rating read back from a file, or handed over in a summary).
    public static func open(_ raw: Data) -> (writer: Data, time: UInt64, item: GossipItem)? {
        guard let env = Wire.open(raw), env.kind == .item, let item = GossipItem(env.payload) else { return nil }
        return (env.sender, env.time, item)
    }

    /// The same without checking the signature: for an item this device checked when it arrived and kept itself.
    public static func peek(_ raw: Data) -> (writer: Data, time: UInt64, item: GossipItem)? {
        guard let env = Wire.peek(raw), env.kind == .item, let item = GossipItem(env.payload) else { return nil }
        return (env.sender, env.time, item)
    }
}
