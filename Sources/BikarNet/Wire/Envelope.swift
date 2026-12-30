import Foundation

/// BikarNet's wire protocol, version 2. There are two kinds of packet.
///
/// **Signed** packets can be checked by anyone who receives them, however they arrived. Greetings are signed (the
/// peers don't share a secret yet), and so is every message meant to spread across the network:
///
///     0      2     3      4            36          44          n-64               n
///     | B1 4B | ver | kind | sender key | time (ms) | payload   | Ed25519 signature |
///
/// **Link** packets travel between two peers who have exchanged greetings, and carry a short code only those two
/// can make (`LinkSecret`). Everything frequent is a link packet:
///
///     0      2      3          7           11          n-12        n
///     | B1 4C | kind | link id  | counter   | payload   | link code |
///
/// The link id is a number the receiver chose for this sender, so it can find the secret without a 32-byte key in
/// every packet. The counter only goes up, which is what lets the receiver refuse replays (`ReplayWindow`).
public enum Wire {
    public static let version: UInt8 = 2
    /// Packets are kept under the smallest size every IPv6 path must carry whole (1,280 bytes, less headers).
    public static let maxPacket = 1200
    /// The largest packet accepted at all.
    static let maxAccepted = 64 * 1024

    static let signedMagic: [UInt8] = [0xB1, 0x4B]
    static let linkMagic: [UInt8] = [0xB1, 0x4C]
    static let cookieMagic: [UInt8] = [0xB1, 0x43]
    static let cookieSize = 16
    static let signedHeader = 44
    static let signatureSize = 64
    static let linkHeader = 11

    public enum SignedKind: UInt8, Sendable {
        /// "Here I am": who the sender is, its half of the key exchange, and where it might be reached.
        case hello = 1
        /// The reply: the same from the other side, plus what it saw of the sender (its address, its clock).
        case welcome = 2
        /// A message for the network, spread from peer to peer (see `GossipItem`).
        case item = 3
    }

    public enum LinkKind: UInt8, Sendable {
        case ping = 1, pong = 2
        /// Where the sender is: its channel, its position along it, and the app's own bytes.
        case presence = 3
        /// Peers the sender is linked to (`PeerEntry`), and a request for them.
        case peers = 4, getPeers = 5
        /// "Tell this peer I want to link", and the telling.
        case introduce = 6, introduced = 7
        /// A packet for another peer, carried by this one; the same packet arriving; and "I didn't carry that" (with why).
        case relay = 8, relayed = 9, relayFailed = 10
        /// A signed item being passed on, with the hops it has left.
        case gossip = 11
        /// Catching up on items missed (`GossipStore`): what I hold, by time bucket; the ids in a bucket; the ones I want.
        case summary = 12, ids = 13, want = 14
        case bye = 15
        /// Asking a relay for a seat (or to keep one); its yes, with the allowance and how long it lasts; its no.
        case relayRequest = 16, relayGrant = 17, relayDenied = 18
        /// The ledger (`ArchiveWire`, docs/ledger.md), sent only to peers whose greeting says they understand them:
        /// slots and versions on offer; the slots wanted; signed records; records taken; the digest tree and a leaf's
        /// entries, asked and answered; and "not now, ask again in so many seconds".
        case ledgerOffer = 19, ledgerWant = 20, ledgerRecords = 21, ledgerAck = 22, ledgerDigests = 23, ledgerEntries = 24, ledgerBusy = 25

        /// The ledger's kinds.
        public var isLedger: Bool { rawValue >= 19 && rawValue <= 25 }
    }

    // MARK: Signed packets

    public struct Signed: Sendable {
        public var kind: SignedKind
        public var sender: Data
        /// The sender's clock, milliseconds since 1970.
        public var time: UInt64
        public var payload: Data
        /// The whole packet as received, for passing on unchanged.
        public var raw: Data
    }

    public static func seal(_ kind: SignedKind, payload: Data, identity: Identity, time: UInt64) -> Data {
        var d = Data(capacity: signedHeader + payload.count + signatureSize)
        d.append(contentsOf: signedMagic)
        d.append(version)
        d.append(kind.rawValue)
        d.append(identity.publicKey)
        d.appendBE(time)
        d.append(payload)
        d.append(NetSimulation.skipsCrypto ? Data(count: signatureSize) : identity.sign(d))
        return d
    }

    /// Parses and verifies a signed packet. Nil for anything malformed, of another version, or forged.
    public static func open(_ data: Data) -> Signed? {
        guard let s = peek(data), verify(s) else { return nil }
        return s
    }

    /// Parses a signed packet without checking its signature, which is the expensive part: cheaper checks (who
    /// sent it, how often, its proof of work) go first, then `verify`.
    public static func peek(_ data: Data) -> Signed? {
        guard isSigned(data), data.count >= signedHeader + signatureSize, data.count <= maxAccepted else { return nil }
        let s = data.startIndex
        guard data[s + 2] == version, let kind = SignedKind(rawValue: data[s + 3]) else { return nil }
        return Signed(kind: kind, sender: data.subdata(in: s + 4 ..< s + 36), time: data.readBE(UInt64.self, at: 36),
                      payload: data.subdata(in: s + signedHeader ..< data.endIndex - signatureSize), raw: Data(data))
    }

    /// Whether a peeked packet's signature is its sender's.
    public static func verify(_ s: Signed) -> Bool {
        NetSimulation.skipsCrypto
            || Identity.verify(Data(s.raw.suffix(signatureSize)), Data(s.raw.prefix(s.raw.count - signatureSize)), key: s.sender)
    }

    public static func isSigned(_ data: Data) -> Bool {
        data.count > 2 && data[data.startIndex] == signedMagic[0] && data[data.startIndex + 1] == signedMagic[1]
    }

    // MARK: Cookies

    /// "Prove you're at that address": the answer to a greeting from an address not yet proved, when the node is
    /// busy or the greeting is smaller than its WELCOME would be. The greeting comes back with the cookie in it.
    ///
    ///     0      2     3                19          27
    ///     | B1 43 | ver | cookie (16)    | echo (8)  |
    ///
    /// `echo` is the greeting's time, so the greeter knows which of its greetings this answers.
    public static func cookie(_ cookie: Data, echo: UInt64) -> Data {
        var d = Data(cookieMagic)
        d.append(version)
        d.append(cookie.prefix(cookieSize))
        d.appendBE(echo)
        return d
    }

    public static func readCookie(_ data: Data) -> (cookie: Data, echo: UInt64)? {
        guard isCookie(data), data.count == 3 + cookieSize + 8, data[data.startIndex + 2] == version else { return nil }
        return (data.subdata(in: data.startIndex + 3 ..< data.startIndex + 3 + cookieSize), data.readBE(UInt64.self, at: 3 + cookieSize))
    }

    public static func isCookie(_ data: Data) -> Bool {
        data.count > 2 && data[data.startIndex] == cookieMagic[0] && data[data.startIndex + 1] == cookieMagic[1]
    }

    // MARK: Link packets

    /// A link packet before its code has been checked: enough to find whose link it claims to be.
    public struct LinkFrame: Sendable {
        public var kind: LinkKind
        public var link: UInt32
        public var counter: UInt32
        public var payload: Data
        /// Everything the code covers, and the code.
        var covered: Data
        var code: Data

        /// Whether the packet really came from the peer holding `secret`.
        public func isGenuine(_ secret: LinkSecret) -> Bool { secret.verify(code, for: covered) }
    }

    public static func seal(_ kind: LinkKind, payload: Data, link: UInt32, counter: UInt32, secret: LinkSecret) -> Data {
        var d = Data(capacity: linkHeader + payload.count + LinkSecret.codeSize)
        d.append(contentsOf: linkMagic)
        d.append(kind.rawValue)
        d.appendBE(link)
        d.appendBE(counter)
        d.append(payload)
        d.append(secret.code(for: d))
        return d
    }

    public static func frame(_ data: Data) -> LinkFrame? {
        guard isLink(data), data.count >= linkHeader + LinkSecret.codeSize, data.count <= maxAccepted else { return nil }
        let s = data.startIndex
        guard let kind = LinkKind(rawValue: data[s + 2]) else { return nil }
        let covered = data.prefix(data.count - LinkSecret.codeSize)
        return LinkFrame(kind: kind, link: data.readBE(UInt32.self, at: 3), counter: data.readBE(UInt32.self, at: 7),
                         payload: data.subdata(in: s + linkHeader ..< data.endIndex - LinkSecret.codeSize),
                         covered: Data(covered), code: Data(data.suffix(LinkSecret.codeSize)))
    }

    public static func isLink(_ data: Data) -> Bool {
        data.count > 2 && data[data.startIndex] == linkMagic[0] && data[data.startIndex + 1] == linkMagic[1]
    }
}
