#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// Defences: what stops a stranger, or a misbehaving peer, from using up a node's processor, memory or bandwidth,
// or using the node to flood someone else.
//
// - Greetings are the one thing a stranger can make a node do real work for (a signature check, a key exchange,
//   a signed reply). Cheap checks go first (the network name, the proof of work, rate limits per address, per
//   host and per identity), and the node spends only so many key exchanges a second on peers it hasn't proved.
// - No reply to an unproved address is bigger than what arrived. A greeting smaller than our WELCOME, or any
//   greeting while the node is busy, gets a 27-byte cookie instead; the greeting comes back with the cookie,
//   which proves the sender is really at that address (as WireGuard and QUIC do). Forged addresses never come
//   back, so they cost a hash and a tiny packet.
// - Greetings we send to addresses that haven't answered are rate-limited too: by address, by place, in all, and by the
//   peer that named them, so what we send on one peer's word is a trickle, however many addresses its lists hold. What
//   a stranger's greeting says of its other addresses counts for nothing until it's linked.
// - What we send a linked peer because it asked (peer lists, messages it missed) comes out of a budget too, and an
//   address it hasn't proved it's at gets nothing but pings (`MeshNode+Links`).
// - Items are limited per link before their signatures are checked, and per writer once they have been (so nobody can
//   spend, or be blamed for, what another only signed long ago or never signed). One identity can't fill the network with
//   messages, and every node enforces it: spam dies one hop out. A key costs nothing to sign with (only a greeting shows its
//   proof of work), so a link can bring us only so many writers we've never met.
// - Peers that send what no honest node would (forged items, floods) collect points; at 100 they're cut off and
//   ignored for ten minutes. Only packets that passed their link code count, so nobody can get an honest peer
//   cut off by forging packets in its name.
extension MeshNode {
    /// What the defences hold.
    struct Defences {
        // Greetings from peers not yet proved.
        var greetFromEndpoint = RateTable<Endpoint>(rate: 1, burst: 6, capacity: 4096)
        var greetFromHost = RateTable<Endpoint>(rate: 20, burst: 60, capacity: 4096)
        /// Charged only once the signature has been checked: anyone can put someone's key on a greeting. A greeting no
        /// newer than one the peer has sent before may be a recording, so those have an allowance of their own.
        var greetFromKey = RateTable<Data>(rate: 1, burst: 10, capacity: 4096)
        var oldGreetFromKey = RateTable<Data>(rate: 1, burst: 10, capacity: 4096)
        /// Greetings a linked relay carries to us, by relay, so that one can't use up the whole of `greetBudget`.
        var greetVia = RateTable<Data>(rate: 10, burst: 30, capacity: 1024)
        /// Signature checks of a WELCOME, or of a linked peer's greeting, by where it came from.
        var greetChecks = RateTable<Endpoint>(rate: 5, burst: 20, capacity: 4096)
        /// Key exchanges a second for unproved greetings, in all. Set by role when the node starts.
        var greetBudget = TokenBucket(rate: 20, burst: 40, now: 0)
        var cookieBudget = TokenBucket(rate: 200, burst: 200, now: 0)
        /// While set, every greeting from an unproved address must carry a cookie.
        var busyUntil: Double = -1
        var cookieKey = SymmetricKey(size: .bits256)
        var oldCookieKey = SymmetricKey(size: .bits256)
        var cookieKeyAt: Double = 0
        /// Cookies other nodes gave us, by their address, and when we last answered one.
        var cookiesHeld: [Endpoint: (cookie: Data, at: Double)] = [:]
        var cookieAnswered: [Endpoint: Double] = [:]
        /// Peers known only from a greeting, and when it came: forgotten if they don't link.
        var provisional: [Data: Double] = [:]

        // Greetings we send to addresses that haven't proved themselves.
        var greetTo = RateTable<Endpoint>(rate: 1, burst: 5, capacity: 4096)
        var greetOutBudget = TokenBucket(rate: 60, burst: 120, now: 0)
        /// The same by host, on the internet: a made-up peer list or DHT answer can name every port of one.
        var greetToHost = RateTable<Endpoint>(rate: 5, burst: 40, capacity: 4096)
        /// And by who named the address: the peer that told us of its owner, or the owner, once we've been linked.
        var greetOnWordOf = RateTable<Data>(rate: 2, burst: 120, capacity: 8192)
        /// Pings and their answers to addresses linked peers haven't proved they're at (`sendPath`).
        var pathPackets = RateTable<Endpoint>(rate: 4, burst: 8, capacity: 4096)

        // Linked peers.
        var linkPackets = RateTable<Data>(rate: 200, burst: 400, capacity: 8192)
        /// Items a link passes on: what it forwards (or repeats) isn't its own doing, so over this they're dropped,
        /// not held against it.
        var linkGossip = RateTable<Data>(rate: 200, burst: 400, capacity: 8192)
        var linkItems = RateTable<Data>(rate: 40, burst: 200, capacity: 8192)
        /// Packets relays carry to us, by relay and the peer it says sent each (only its word: it mustn't use up what
        /// that peer sends another way), and by relay: dropped over these, and never held against the relay (it carries
        /// what others send).
        var relayedFrom = RateTable<Data>(rate: 200, burst: 400, capacity: 8192)
        var relayedVia = RateTable<Data>(rate: 2000, burst: 4000, capacity: 1024)
        /// As a relay: what one sender may have carried on someone else's seat (`MeshNode+Relay`): greetings by sender
        /// and seat holder, everything by sender.
        var relayGreetings = RateTable<Data>(rate: 1, burst: 3, capacity: 8192)
        var relayReplies = RateTable<Data>(rate: 200, burst: 400, capacity: 8192)
        /// Bytes sent to a link in answer to its summaries, ids and wants, and to all of them. What's over is asked for
        /// again at the next summary, seconds later.
        var answers = RateTable<Data>(rate: 32_000, burst: 128_000, capacity: 8192)
        var answerBudget = TokenBucket(rate: 128_000, burst: 512_000, now: 0)
        /// Answers to GETPEERS. (A monitor asks each link every 15 s, or oftener if it has only a few.)
        var peerLists = RateTable<Data>(rate: 0.2, burst: 3, capacity: 8192)
        /// Summaries and ids from a link: each makes us go through what we hold. (An honest link sends a summary every
        /// few seconds at most, and answers one with up to twelve lots of ids.)
        var summaries = RateTable<Data>(rate: 1, burst: 8, capacity: 8192)
        var idLists = RateTable<Data>(rate: 10, burst: 60, capacity: 8192)
        /// As the introducer: how often we pass on a peer's wish to meet another, by the pair, by who asks and by who's
        /// told. Without these, a few peers asking could have us flood a third, which would cut us off for it.
        var introducePair = RateTable<Data>(rate: 0.2, burst: 3, capacity: 20_000)
        var introduceAsker = RateTable<Data>(rate: 5, burst: 200, capacity: 8192)
        var introduceTarget = RateTable<Data>(rate: 20, burst: 100, capacity: 8192)
        /// Introductions made to us, by introducer, and by the peer introduced.
        var introductions = RateTable<Data>(rate: 10, burst: 100, capacity: 8192)
        var introducedKey = RateTable<Data>(rate: 0.5, burst: 4, capacity: 8192)
        var itemChecks = TokenBucket(rate: 300, burst: 600, now: 0)
        /// Items by writer: those signed in the last half minute, and older ones (the network catching up, or somebody
        /// playing them back), which so can't use up what the writer has for the race it's in.
        var writers = RateTable<Data>(rate: 0.5, burst: 40, capacity: 20_000)
        var writersCatchingUp = RateTable<Data>(rate: 0.5, burst: 100, capacity: 20_000)
        /// Items by writers we haven't met, by the link that brings them.
        var newWriters = RateTable<Data>(rate: 4, burst: 200, capacity: 8192)
        /// Writers we've taken an item from, and when they were last heard: met, whoever brings their next one.
        var writersMet: [Data: Double] = [:]
        var writerDrops: [Data: (count: Int, since: Double)] = [:]
        var muted: [Data: Double] = [:]
        var scores: [Data: (points: Double, at: Double)] = [:]
        var banned: [Data: Double] = [:]
        var lastTidy: Double = 0

        var stats = DefenceStats()

        /// A relay node or monitor meets far more strangers than a phone, on a machine with more to spare.
        mutating func configure(busy: Bool, now: Double) {
            let scale: Double = busy ? 10 : 1
            greetBudget = TokenBucket(rate: 20 * scale, burst: 40 * scale, now: now)
            cookieBudget = TokenBucket(rate: 200 * scale, burst: 200 * scale, now: now)
            // Riders greet a relay far more than it greets them.
            greetOutBudget = TokenBucket(rate: busy ? 120 : 60, burst: busy ? 240 : 120, now: now)
            itemChecks = TokenBucket(rate: 300 * scale, burst: 600 * scale, now: now)
            answerBudget = TokenBucket(rate: 128_000 * scale, burst: 512_000 * scale, now: now)
            greetVia = RateTable(rate: 10 * scale, burst: 30 * scale, capacity: 1024)
            introductions = RateTable(rate: 10 * scale, burst: 100 * scale, capacity: 8192)
            cookieKeyAt = now
        }
    }

    static let banSeconds: Double = 600
    static let banPoints: Double = 100
    /// Points forgotten a second: an honest peer's odd slip fades; a flood doesn't.
    static let pointsDecay: Double = 1
    var provisionalCap: Int { card.role == .peer ? 512 : 4096 }

    // MARK: Greetings that arrive

    /// Whether a greeting may go on to the expensive part (the signature check and key exchange). Answers the
    /// sender with a cookie when that's what's needed.
    func admitGreeting(_ env: Wire.Signed, _ h: Handshake, from ep: Endpoint, relayedBy: Data?, size: Int) -> Bool {
        let key = env.sender, now = clock()
        if isBanned(key, now) { return false }
        // The network and the proof of work: one hash, before any signature. A card bigger than any real one is refused.
        guard accept(h.card, key: key), h.card.profile.count <= Handshake.maxProfile else { return false }
        // A WELCOME must answer a greeting we sent in the last half minute, from where we sent it: a stranger can't
        // make us do anything, and a recorded one played back from elsewhere is nothing.
        if env.kind == .welcome {
            guard hellos.contains(h.echo, from: relayedBy == nil ? ep : nil, now: now) else { return false }
            return defences.greetChecks.take(ep, now: now) || refuse()
        }
        // Carried by a linked relay: no address to prove (the relay's is proved), but the key exchange still
        // comes out of the budget, so a relay can't make us do unlimited work for others.
        if let relay = relayedBy {
            guard defences.greetVia.take(relay, now: now), defences.greetBudget.take(now: now) else { return refuse() }
            defences.stats.greetingsAnswered += 1
            return true
        }
        // A linked peer at the address it has already proved.
        if peers[key]?.isProved(at: ep) == true { return defences.greetChecks.take(ep, now: now) || refuse() }
        // A greeting from an address we've never sent to: the internet can reach us unasked.
        if !ep.isPrivate, sentTo[ep] == nil { unsolicitedAt = now }
        guard defences.greetFromEndpoint.take(ep, now: now), defences.greetFromHost.take(ep.site, now: now) else { return refuse() }
        if let c = h.cookie, cookieIsValid(c, from: ep, key: key) {
            defences.stats.greetingsAnswered += 1
            return true
        }
        var busy = now < defences.busyUntil
        if !busy, !defences.greetBudget.take(now: now) {
            busy = true
            defences.busyUntil = now + 10
        }
        if busy || size < welcomeSize(echo: env.time, seen: ep, full: peers[key].map { $0.linked && !$0.withholds } ?? false) {
            if defences.cookieBudget.take(now: now) {
                raw(Wire.cookie(makeCookie(for: ep, key: key, using: defences.cookieKey), echo: env.time), to: ep)
                defences.stats.cookiesSent += 1
            }
            return false
        }
        defences.stats.greetingsAnswered += 1
        return true
    }

    /// Charges a greeting, its signature checked, to the identity that signed it. (A WELCOME answers a greeting of ours,
    /// once: it needs no limit.)
    func chargeGreeting(_ env: Wire.Signed) -> Bool {
        guard env.kind == .hello else { return true }
        let now = clock()
        if let p = peers[env.sender], env.time <= p.greetedAt { return defences.oldGreetFromKey.take(env.sender, now: now) || refuse() }
        return defences.greetFromKey.take(env.sender, now: now) || refuse()
    }

    private func refuse() -> Bool {
        defences.stats.greetingsRefused += 1
        return false
    }

    /// The size of the WELCOME we'd send in answer to a greeting stamped `echo` from `seen` (without signing it):
    /// with our card in it (`full`), or without.
    func welcomeSize(echo: UInt64, seen: Endpoint?, full: Bool = false) -> Int {
        Wire.signedHeader + handshake(full: full, echo: echo, seen: seen, to: seen).encoded().count + Wire.signatureSize
    }

    func makeCookie(for ep: Endpoint, key: Data, using secret: SymmetricKey) -> Data {
        var w = ByteWriter(capacity: 50)
        ep.write(to: &w)
        w.bytes(key)
        return Data(HMAC<SHA256>.authenticationCode(for: w.data, using: secret)).prefix(Wire.cookieSize)
    }

    func cookieIsValid(_ cookie: Data, from ep: Endpoint, key: Data) -> Bool {
        cookie == makeCookie(for: ep, key: key, using: defences.cookieKey) || cookie == makeCookie(for: ep, key: key, using: defences.oldCookieKey)
    }

    /// Someone we greeted wants proof we're at this address: greet them again, with their cookie. Only an address we
    /// greeted, for a greeting it hasn't answered yet (each answers once), and out of the same budget as any greeting:
    /// a cookie forged from someone else's address can't make us send them anything.
    func receiveCookie(_ data: Data, from ep: Endpoint) {
        let now = clock()
        guard let (cookie, echo) = Wire.readCookie(data), let sent = hellos.take(echo, from: ep, now: now) else { return }
        if defences.cookiesHeld.count > 1024 { defences.cookiesHeld = defences.cookiesHeld.filter { now - $0.value.at < 50 } }
        defences.cookiesHeld[ep] = (cookie, now)
        guard now - (defences.cookieAnswered[ep] ?? -1e9) > 1 else { return }
        let proved = sent.peer.flatMap { peers[$0] }?.isProved(at: ep) ?? false
        guard mayGreet(ep, proved: proved) else { return }
        defences.cookieAnswered[ep] = now
        let full = sent.peer.map { cardGoes(to: $0, proved: proved) } ?? false
        let hello = makeHello(padded: true, cookie: cookie, exchange: sent.exchange, full: full, to: ep)
        noteSent(hello, to: ep, exchange: sent.exchange, peer: sent.peer, full: full)
        raw(hello, to: ep)
    }

    /// A cookie we hold for an address, if it's fresh enough to use (cookies last one to two minutes).
    func heldCookie(for ep: Endpoint) -> Data? {
        guard let c = defences.cookiesHeld[ep], clock() - c.at < 50 else { return nil }
        return c.cookie
    }

    /// Notes a peer known only from a greeting. Too many such, and the oldest that hasn't linked is forgotten.
    func noteProvisional(_ key: Data) {
        let now = clock()
        defences.provisional[key] = now
        guard defences.provisional.count > provisionalCap else { return }
        if let oldest = defences.provisional.min(by: { $0.value < $1.value })?.key { forgetProvisional(oldest) }
    }

    /// Forgets a peer known only from a greeting, unless it has linked since (then it's simply no longer
    /// provisional). A real peer that wants us greets again; a forged one claiming to be nearby would otherwise
    /// be tried for ever.
    private func forgetProvisional(_ key: Data) {
        defences.provisional[key] = nil
        guard let p = peers[key], !p.linked else { return }
        forget(key)
    }

    // MARK: Greetings we send

    /// Whether we may greet an address now (and if so, it's counted): not if we've greeted it (or everyone) too much
    /// lately. Asked before a greeting is signed. `proved`: it's a linked peer's own address, which is always allowed.
    /// `onWordOf`: the peer expected there, whose addresses are only as good as the word of whoever gave them.
    func mayGreet(_ ep: Endpoint, proved: Bool = false, onWordOf key: Data? = nil) -> Bool {
        guard !proved else { return true }
        let now = clock()
        guard defences.greetTo.take(ep, now: now), ep.isPrivate || defences.greetToHost.take(ep.site, now: now),
              ep.isPrivate || wordIsGood(for: key, now: now), defences.greetOutBudget.take(now: now) else {
            defences.stats.greetingsHeld += 1
            return false
        }
        return true
    }

    /// Whether any of those who gave us a peer's addresses still has greetings to its name (and if so, one is counted):
    /// the peers that told us of it, and itself, if it has ever been linked.
    private func wordIsGood(for key: Data?, now: Double) -> Bool {
        guard let key, let p = peers[key] else { return true }
        let givers = p.via + (p.linkedAt > 0 ? [key] : [])
        return givers.isEmpty || givers.contains { defences.greetOnWordOf.take($0, now: now) }
    }

    // MARK: Linked peers

    /// Whether a genuine link packet from a linked peer may be handled: it isn't cut off, and isn't flooding.
    /// - Items it passes on (`gossip`), introductions it makes and packets it carries for others (`relayed`) aren't its own doing: over their
    ///   limits they're dropped, and nothing is held against it. A carried packet counts against the peer it says sent
    ///   it (by that relay), whose own link packets inside are then judged as that peer's.
    /// - Anything else over the limit earns points (see `penalise`).
    func admitLinkPacket(from key: Data, kind: Wire.LinkKind = .ping, payload: Data = Data(), now: Double) -> Bool {
        if isBanned(key, now) { return false }
        switch kind {
        case .gossip:
            return defences.linkGossip.take(key, now: now)
        case .relayed:
            guard payload.count > 32, defences.relayedVia.take(key, now: now) else { return false }
            return defences.relayedFrom.take(key + payload.prefix(32), now: now)
        // Dropped over their limits, and not held against the link: an older relay passes on as many introductions as
        // it's asked to, and the rest cost only what we'd spend on them.
        case .introduced: return defences.introductions.take(key, now: now)
        case .summary: return defences.summaries.take(key, now: now)
        case .ids: return defences.idLists.take(key, now: now)
        default:
            // The ledger's packets come only from a peer whose greeting said it speaks them (`+Archive`). From any other
            // they're dropped unread, and not held against it. Otherwise they share the link's allowance: a busy
            // server's answers are a few a second, and saying busy is never held against it.
            if kind.isLedger, !(peers[key].map { $0.archives || $0.ledgerClient } ?? false) { return false }
            guard defences.linkPackets.take(key, now: now) else {
                penalise(key, 0.2, now: now)
                return false
            }
            return true
        }
    }

    /// Whether `bytes` may go to a link in answer to what it asked for (and if so, they're counted).
    func mayAnswer(_ key: Data, bytes: Int, now: Double) -> Bool {
        let cost = Double(bytes)
        guard defences.answerBudget.available(now: now) >= cost, defences.answers.take(key, cost: cost, now: now) else { return false }
        return defences.answerBudget.take(cost, now: now)
    }

    /// Whether to look at a new item arriving over a link, before its signature is checked: the link isn't
    /// sending more than any honest peer would, and its writer isn't muted. (Nothing is held against the writer yet:
    /// whoever sent this may only have put its name on it.)
    func mayCheckItem(writer: Data, from link: Data, now: Double) -> Bool {
        if isMuted(writer, now) { return refuseItem() }
        // One we've met: linked or greeted (it has done its proof of work), or its items have come before.
        let met = writer == link || peers[writer]?.card != nil || defences.writersMet[writer] != nil
        guard defences.linkItems.take(link, now: now), met || defences.newWriters.take(link, now: now), defences.itemChecks.take(now: now) else { return refuseItem() }
        return true
    }

    /// Charges a checked item to its writer: false if it's over the writer's allowance, and dropped. A writer that keeps
    /// sending new ones over it is muted for ten minutes (old ones being caught up on don't count: they're the network
    /// catching up, not the writer, and have an allowance of their own).
    func chargeWriter(_ writer: Data, time: UInt64, now: Double) -> Bool {
        defer { meetWriter(writer, now: now) }
        guard abs(wall() - Double(time) / 1000) < 30 else { return defences.writersCatchingUp.take(writer, now: now) || refuseItem() }
        if defences.writers.take(writer, now: now) { return true }
        defences.stats.itemsRefused += 1
        var d = defences.writerDrops[writer] ?? (0, now)
        if now - d.since > 120 { d = (0, now) }
        d.count += 1
        defences.writerDrops[writer] = d
        if d.count >= 30 {
            defences.writerDrops[writer] = nil
            defences.muted[writer] = now + Self.banSeconds
            defences.stats.writersMuted += 1
            if peers[writer]?.linked == true { penalise(writer, Self.banPoints, now: now) }
        }
        return false
    }

    private func meetWriter(_ writer: Data, now: Double) {
        if defences.writersMet[writer] == nil, defences.writersMet.count >= 20_000 { defences.writersMet = [:] }
        defences.writersMet[writer] = now
    }

    func refuseItem() -> Bool {
        defences.stats.itemsRefused += 1
        return false
    }

    /// Adds points to a linked peer for something no honest node would do. At 100 it's cut off.
    func penalise(_ key: Data, _ points: Double, now: Double) {
        var s = defences.scores[key] ?? (0, now)
        s.points = max(0, s.points - (now - s.at) * Self.pointsDecay) + points
        s.at = now
        guard s.points >= Self.banPoints else {
            defences.scores[key] = s
            return
        }
        defences.scores[key] = nil
        defences.banned[key] = now + Self.banSeconds
        defences.stats.peersBanned += 1
        if peers[key]?.linked == true { sendLink(.bye, Data(), to: key) }
        unlink(key, wanted: false)
        forget(key)
        seats[key] = nil
    }

    func isBanned(_ key: Data, _ now: Double) -> Bool { (defences.banned[key] ?? 0) > now }
    func isMuted(_ key: Data, _ now: Double) -> Bool { (defences.muted[key] ?? 0) > now }

    // MARK: Upkeep

    func defenceUpkeep(_ now: Double) {
        if now - defences.cookieKeyAt > 60 {
            defences.oldCookieKey = defences.cookieKey
            defences.cookieKey = SymmetricKey(size: .bits256)
            defences.cookieKeyAt = now
        }
        guard now - defences.lastTidy > 10 else { return }
        defences.lastTidy = now
        for (key, at) in defences.provisional where now - at > 60 { forgetProvisional(key) }
        defences.banned = defences.banned.filter { $0.value > now }
        defences.muted = defences.muted.filter { $0.value > now }
        defences.scores = defences.scores.filter { $0.value.points - (now - $0.value.at) * Self.pointsDecay > 0 }
        defences.writerDrops = defences.writerDrops.filter { now - $0.value.since < 120 }
        defences.cookiesHeld = defences.cookiesHeld.filter { now - $0.value.at < 50 }
        defences.cookieAnswered = defences.cookieAnswered.filter { now - $0.value < 5 }
        defences.greetFromEndpoint.tidy(now: now)
        defences.greetFromHost.tidy(now: now)
        defences.greetFromKey.tidy(now: now)
        defences.oldGreetFromKey.tidy(now: now)
        defences.greetChecks.tidy(now: now)
        defences.pathPackets.tidy(now: now)
        defences.answers.tidy(now: now)
        defences.peerLists.tidy(now: now)
        defences.writersCatchingUp.tidy(now: now)
        defences.greetTo.tidy(now: now)
        defences.greetToHost.tidy(now: now)
        defences.greetOnWordOf.tidy(now: now)
        defences.greetVia.tidy(now: now)
        defences.summaries.tidy(now: now)
        defences.idLists.tidy(now: now)
        defences.introducePair.tidy(now: now)
        defences.introduceAsker.tidy(now: now)
        defences.introduceTarget.tidy(now: now)
        defences.introductions.tidy(now: now)
        defences.introducedKey.tidy(now: now)
        defences.linkPackets.tidy(now: now)
        defences.linkGossip.tidy(now: now)
        defences.relayedFrom.tidy(now: now)
        defences.relayedVia.tidy(now: now)
        defences.relayGreetings.tidy(now: now)
        defences.relayReplies.tidy(now: now)
        defences.linkItems.tidy(now: now)
        defences.writers.tidy(now: now)
        defences.newWriters.tidy(now: now)
        // As long as the network keeps their items.
        defences.writersMet = defences.writersMet.filter { now - $0.value < 1200 }
    }
}

/// What the defences have turned away, since the node started.
public struct DefenceStats: Sendable, Equatable {
    /// Greetings answered with a cookie (the sender had to prove its address).
    public var cookiesSent = 0
    /// Greetings from unproved addresses that went on to a key exchange and a WELCOME.
    public var greetingsAnswered = 0
    /// Greetings dropped for coming too fast (from one address, host or identity).
    public var greetingsRefused = 0
    /// Greetings we didn't send, to addresses we'd greeted too much lately.
    public var greetingsHeld = 0
    /// Items dropped: over a link's or a writer's allowance, or from a muted writer.
    public var itemsRefused = 0
    public var writersMuted = 0
    /// Linked peers cut off for misbehaving.
    public var peersBanned = 0
    public init() {}
}
