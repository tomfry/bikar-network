import Foundation

// Greeting peers, proving who's who, and keeping links alive.
//
// A link is made in three steps, and nothing is trusted before the step that proves it:
//
//   A → B   HELLO    signed: who A is, A's half of a key exchange, where A might be reached
//   B → A   WELCOME  signed: the same from B, plus A's HELLO time echoed back
//   A → B   (any link packet, coded with the secret both now share)
//
// The echo proves to A that B is answering this greeting, not replaying an old one: A remembers each greeting's
// time and where it went, and takes a WELCOME only from there, once. The first link packet proves to B that A
// holds the key it claims. Until then B has sent one packet no bigger than the one it received, so a forged HELLO can't
// be used to flood someone else.
//
// A genuine packet proves who sent it, not where they are: a peer can write someone else's address on its own packets.
// So a new address, a new link's or one a link's packets start coming from, is asked to prove itself first: it's sent a
// PING holding a random number, and only the PONG that echoes it makes it the link's address (`heard`, `proves`). Every
// version echoes a PING. Until then the link stays where it was, and an address with nothing proved gets only pings and
// their answers. So a peer can change networks mid-ride (its next packet begins the move), and nobody, linked or not,
// can point a link at someone else.
//
// Each link session has a key exchange of its own on our side (`Peer.exchange`), made fresh when a session ends.
// A peer that has forgotten us and meets a replay of our old greeting makes a new secret, which the recorded link
// packets don't match.
//
// A rider's card (name, flag, kit…) goes only to a peer whose link is proved: greetings to addresses that haven't
// proved themselves withhold it (flag 16), and the card follows as soon as the link is made (`sendCard`).
extension MeshNode {
    // MARK: Greetings

    /// Our greeting, with `exchange` as our half of the key exchange. Without `full`, the card's profile is
    /// withheld. `ep`: where it's going (nil: through a relay).
    func handshake(exchange x: Data? = nil, full: Bool = false, echo: UInt64 = 0, seen: Endpoint? = nil, to ep: Endpoint? = nil) -> Handshake {
        var h = Handshake(card: card, exchange: x ?? exchange.publicKey, linkSalt: linkSalt, channel: channel,
                          position: channel > 0 ? position : nil, relays: willRelay, addresses: ownAddresses(for: ep), echo: echo, seen: seen)
        h.withheld = !full && !actAsVersion09
        h.archives = archive.server
        h.ledgerClient = archive.isDevice
        return h
    }

    /// A signed HELLO, stamped now. Note where it goes (`noteSent`): a WELCOME has to answer one from there.
    /// - `padded`: sent straight to an address, so made a little bigger than our own WELCOME with the card in. A node
    ///   answers an unproved address with nothing bigger than what arrived, so a peer whose WELCOME is about the size
    ///   of ours answers at once; one with a bigger WELCOME sends a cookie first. A greeting without the card is
    ///   padded to the same size as one with it.
    /// - `cookie`: the one the receiver gave us, proving we're at this address.
    /// - `exchange`: our half of the key exchange (the run's, for an address we can't put a name to).
    /// - `full`: the card goes too (only to a peer whose link is proved).
    func makeHello(padded: Bool, cookie: Data? = nil, exchange x: LinkExchange? = nil, full: Bool = false, to ep: Endpoint? = nil) -> Data {
        let time = wallMs
        var h = handshake(exchange: (x ?? exchange).publicKey, full: full, to: ep)
        h.cookie = cookie
        var payload = h.encoded()
        if padded {
            var withCard = h
            withCard.withheld = false
            let target = withCard.encoded().count + 128
            let room = Wire.maxPacket - Wire.signedHeader - Wire.signatureSize - payload.count
            payload.append(Data(count: max(0, min(room, target - payload.count))))
        }
        return Wire.seal(.hello, payload: payload, identity: identity, time: time)
    }

    /// Remembers a greeting we're sending: where to (nil: through a relay), the exchange it carried, and for which
    /// peer; and what that peer now holds of our key and our card.
    func noteSent(_ hello: Data, to ep: Endpoint?, exchange x: LinkExchange, peer key: Data?, full: Bool) {
        hellos.note(time: hello.readBE(UInt64.self, at: 36), to: ep, exchange: x, peer: key, now: clock())
        guard let key, var p = peers[key] else { return }
        if p.exchange?.publicKey == x.publicKey { p.exchangeSent = true }
        // A version that takes an empty profile as empty has lost our card; a newer one keeps it.
        if full { p.cardSent = true } else if !p.withholds { p.cardSent = false }
        peers[key] = p
    }

    /// Whether our card goes to `key` on a greeting: a proved address (or through a relay to a linked peer) always;
    /// and a linked peer of a version that doesn't know withheld cards gets it everywhere, so greeting its other
    /// addresses doesn't wipe our card there.
    func cardGoes(to key: Data, proved: Bool) -> Bool {
        if actAsVersion09 { return true }
        guard let p = peers[key] else { return false }
        return proved || (p.linked && !p.withholds)
    }

    /// Our half of the key exchange for this session with a known peer, made the first time it's needed.
    func sessionExchange(_ key: Data) -> LinkExchange {
        if actAsVersion09 { return exchange }
        if let x = peers[key]?.exchange { return x }
        let x = LinkExchange()
        peers[key]?.exchange = x
        return x
    }

    /// Greets an address, as long as we haven't greeted it (or everyone) too much lately: checked before anything is
    /// signed. `peer`: who we expect there (their session's exchange and card rules); nil for an address we can't
    /// put a name to yet. False if held back.
    @discardableResult
    func sendHello(to ep: Endpoint, peer key: Data? = nil) -> Bool {
        guard transport.reach.canReach(ep) else { return true }
        let p = key.flatMap { peers[$0] }
        let proved = p?.isProved(at: ep) ?? false
        guard mayGreet(ep, proved: proved, onWordOf: key) else { return false }
        let x = key.map(sessionExchange) ?? exchange
        let full = key.map { cardGoes(to: $0, proved: proved) } ?? false
        let hello = makeHello(padded: true, cookie: heldCookie(for: ep), exchange: x, full: full, to: ep)
        noteSent(hello, to: ep, exchange: x, peer: key, full: full)
        raw(hello, to: ep)
        return true
    }

    /// Greets a known peer everywhere it might be: its address, its other candidates, and through its relay.
    func sendHello(toPeer key: Data) {
        guard let p = peers[key] else { return }
        var targets = p.candidates.filter { transport.reach.canReach($0) }.prefix(4).map { $0 }
        if let ep = p.endpoint, p.endpointProved || !p.linked, !targets.contains(ep) { targets.insert(ep, at: 0) }
        guard !targets.isEmpty || p.relay != nil else { return }
        let x = sessionExchange(key)
        // One greeting does for every address of the same kind.
        var plain: [[Bool]: Data] = [:]
        for ep in targets {
            let proved = p.isProved(at: ep)
            guard mayGreet(ep, proved: proved, onWordOf: key) else { continue }
            let full = cardGoes(to: key, proved: proved)
            let hello: Data
            if let c = heldCookie(for: ep) { hello = makeHello(padded: true, cookie: c, exchange: x, full: full, to: ep) } else {
                let made = plain[[full, ep.isPrivate]] ?? makeHello(padded: true, exchange: x, full: full, to: ep)
                plain[[full, ep.isPrivate]] = made
                hello = made
            }
            noteSent(hello, to: ep, exchange: x, peer: key, full: full)
            raw(hello, to: ep)
        }
        if let r = p.relay {
            let full = p.linked
            let hello = makeHello(padded: false, exchange: x, full: full)
            if sendViaRelay(hello, target: key, relay: r) { noteSent(hello, to: nil, exchange: x, peer: key, full: full) }
        }
    }

    /// Our card, to a linked peer, the way its link packets go: to its proved address, or through its relay. Sent
    /// when a link is made (greetings before then withheld it) and when the card changes. A HELLO, so every version
    /// takes it.
    func sendCard(to key: Data, force: Bool = false) {
        guard let p = peers[key], p.isReached else { return }
        let now = clock()
        guard force || now - p.lastCardSent > 2 else { return }
        peers[key]!.lastCardSent = now
        let x = sessionExchange(key)
        if p.relay == nil, let ep = p.endpoint {
            let hello = makeHello(padded: true, cookie: heldCookie(for: ep), exchange: x, full: true, to: ep)
            noteSent(hello, to: ep, exchange: x, peer: key, full: true)
            raw(hello, to: ep)
        } else if let r = p.relay {
            let hello = makeHello(padded: false, exchange: x, full: true)
            if sendViaRelay(hello, target: key, relay: r) { noteSent(hello, to: nil, exchange: x, peer: key, full: true) }
        }
    }

    /// The id a peer puts on link packets addressed to us.
    func linkID(from key: Data) -> UInt32 { Handshake.linkID(salt: linkSalt, receiver: identity.publicKey, sender: key) }

    /// Whether the id on `key`'s link packets belongs to another peer we're linked to. Two keys rarely come to the same
    /// four bytes by chance; one made to must not take over the other's link.
    private func linkIDIsTaken(by key: Data) -> Bool {
        guard let owner = linkIndex[linkID(from: key)], owner != key else { return false }
        return peers[owner]?.linked == true
    }

    /// Lets go of the id on a peer's link packets (if it's still that peer's).
    func releaseLinkID(of key: Data) {
        let id = linkID(from: key)
        if linkIndex[id] == key { linkIndex[id] = nil }
    }

    func accept(_ c: NodeCard, key: Data) -> Bool {
        c.network == config.network && Identity.checkWork(key: key, nonce: c.pow, bits: config.powBits)
    }

    /// Adds addresses to the front of a peer's candidates (newest first), keeping six. Private and loopback addresses
    /// count only from a peer on our own network (`fromLAN`): anyone else could use them to have us greet machines on
    /// our network, or our own.
    func merge(_ fresh: [Endpoint], into p: inout Peer, fromLAN: Bool = true) {
        for ep in fresh.reversed() where ep.isUsable && !isSelf(ep) && (fromLAN || !ep.isPrivate) {
            p.candidates.removeAll { $0 == ep }
            p.candidates.insert(ep, at: 0)
        }
        if p.candidates.count > 6 { p.candidates.removeLast(p.candidates.count - 6) }
    }

    /// The secret shared with a peer greeting with exchange key `theirs`, our half being `mine`: the one we hold if
    /// neither has changed (a key exchange is the costly part of a greeting), else a new one.
    private func secret(for p: Peer, theirs: Data, mine: LinkExchange) -> LinkSecret? {
        if p.theirExchange == theirs, p.secretMine == mine.publicKey, let s = p.secret { return s }
        return LinkSecret(mine: mine, theirExchange: theirs, myID: identity.publicKey, theirID: p.key)
    }

    /// Makes `s` the link's secret. A new secret starts a new count of packets.
    private func install(_ s: LinkSecret, mine: Data, theirs: Data, link: UInt32, into p: inout Peer) {
        if p.theirExchange != theirs || p.secretMine != mine { p.window = ReplayWindow(); p.presenceCounter = 0 }
        p.secret = s
        p.secretMine = mine
        p.theirExchange = theirs
        p.theirLink = link
        p.pending = nil
    }

    /// The card in a greeting. One whose profile is withheld leaves the profile we hold as it is. What the greeting
    /// says the peer does with the ledger comes with it.
    private func adoptCard(_ h: Handshake, into p: inout Peer) {
        p.archives = h.archives
        p.ledgerClient = h.ledgerClient
        var c = h.card
        if h.withheld, !actAsVersion09 {
            p.withholds = true
            c.profile = p.card?.profile ?? Data()
        }
        p.card = c
    }

    /// Observers linked at once (`MeshConfig.maxObservers`).
    var observerCap: Int { card.role == .relay ? config.maxObservers * 4 : config.maxObservers }

    /// Whether a relay node has room for another link, to a peer at `ep` (nil: through a relay). Its links stop at
    /// `MeshConfig.maxLinks`. Once three quarters are taken, one place (an IPv4 address, an IPv6 /48) that already has a
    /// quarter of them gets no more, so nobody can fill the rest from one machine. A bot fleet, or the riders behind one
    /// mobile network's address, stay well under that, and a link that's made is never dropped for it. (A rider's node
    /// has its own rules: `receiveHello`, `chooseWanted`.)
    func hasRoom(for ep: Endpoint?) -> Bool {
        guard card.role == .relay else { return true }
        var links = 0, here = 0
        for k in linkedKeys {
            guard let p = peers[k], !p.isObserver else { continue }
            links += 1
            if let ep, p.relay == nil, p.endpoint?.area == ep.area { here += 1 }
        }
        guard links < config.maxLinks else { return false }
        return links < config.maxLinks * 3 / 4 || here < max(config.maxLinks / 4, 32)
    }

    /// A greeting that has passed `admitGreeting` and its signature check.
    func receiveHello(_ env: Wire.Signed, _ h: Handshake, from ep: Endpoint, relayedBy: Data?) {
        let key = env.sender, now = clock()
        guard !linkIDIsTaken(by: key) else { return }
        let isNew = peers[key] == nil
        var p = peers[key] ?? Peer(key: key, source: relayedBy == nil ? (ep.isPrivate ? "lan" : "inbound") : "relay", firstSeen: now)
        if !p.linked {
            if h.card.role == .observer {
                // A monitor watches and never rides: a few at a time, whatever room there is for riders.
                if card.role != .observer, linkedPeers.filter(\.isObserver).count >= observerCap { return }
            } else {
                // Full: a peer we didn't ask for is turned away unanswered (it stops trying after a few goes).
                let limit = (near(h) ? config.maxLinks * 2 : config.maxLinks) + 10
                if card.role == .relay {
                    guard hasRoom(for: relayedBy == nil ? ep : nil) else { return }
                } else if linkedKeys.count >= limit, !p.wanted {
                    return
                }
            }
            if relayedBy != nil {
                // Nor is one answered through a relay only to be let go at once for a nearer one (`trimRelayed`).
                var asked = p
                asked.channel = h.channel
                if let pos = h.position { asked.position = pos }
                guard mayRelay(to: asked, relayed: linkedPeers.filter { $0.relay != nil }) else { return }
            }
        }
        let mine = actAsVersion09 ? exchange : (p.exchange ?? LinkExchange())
        p.exchange = mine
        guard let secret = secret(for: p, theirs: h.exchange, mine: mine) else { return }
        // Where the greeting came from: proved if it's where the link already is (or the relay carrying it).
        let proved = relayedBy == nil ? (p.isProved(at: ep) && p.relay == nil) : p.linked
        // A linked peer's older greeting, played back: what it says of the peer is out of date. It's compared only with the
        // peer's own newer ones, never with our clock, and only while linked: a peer whose clock is wrong links as any does.
        let isOld = p.linked && env.time < p.greetedAt
        if !isOld {
            p.greetedAt = env.time
            adoptCard(h, into: &p)
            p.relays = h.relays
            p.channel = h.channel
            if let pos = h.position { p.position = pos }
            // A linked peer's address moves only when it proves a new one: a greeting replayed from elsewhere adds nothing.
            let fromLAN = relayedBy == nil && ep.isPrivate
            if p.linked {
                merge(h.addresses, into: &p, fromLAN: fromLAN)
            } else {
                p.claimed = h.addresses.filter { fromLAN || !$0.isPrivate }
                if relayedBy == nil { merge([ep], into: &p, fromLAN: fromLAN) }
            }
        }
        let theirLink = Handshake.linkID(salt: h.linkSalt, receiver: key, sender: identity.publicKey)
        if p.linked, p.theirExchange != h.exchange || p.secretMine != mine.publicKey {
            // A linked peer greeting with a new key exchange has restarted (or begun a new session), or this is an
            // old greeting replayed. The link carries on as it is until a link packet proves the new secret is live.
            // One that's certainly old doesn't push out a newer one's secret while that has its chance.
            if !(isOld && p.pending != nil && now - p.pendingAt < 10) {
                p.pending = (secret, h.exchange, theirLink, mine.publicKey)
                p.pendingAt = now
            }
        } else if !p.linked {
            install(secret, mine: mine.publicKey, theirs: h.exchange, link: theirLink, into: &p)
            if let r = relayedBy {
                p.relay = r
                noteVia(r, for: &p)
            }
        }
        p.exchangeSent = true
        let full = proved || (p.linked && !p.withholds)
        if full { p.cardSent = true } else if !p.withholds { p.cardSent = false }
        linkIndex[linkID(from: key)] = key
        peers[key] = p
        if isNew { noteProvisional(key) }
        let direct = relayedBy == nil ? ep : nil
        let welcome = sealSigned(.welcome, handshake(exchange: mine.publicKey, full: full, echo: env.time, seen: direct, to: direct).encoded())
        if let r = relayedBy { sendViaRelay(welcome, target: key, relay: r) } else { raw(welcome, to: ep) }
    }

    private func near(_ h: Handshake) -> Bool {
        guard channel > 0, h.channel == channel, let pos = h.position else { return false }
        return gap(to: pos) < 600
    }

    /// An answer to one of our greetings (`admitGreeting` has checked it answers one we sent there in the last half
    /// minute). The greeting it answers is used up.
    func receiveWelcome(_ env: Wire.Signed, _ h: Handshake, from ep: Endpoint, relayedBy: Data?) {
        let key = env.sender, now = clock()
        guard !linkIDIsTaken(by: key), let sent = hellos.take(h.echo, from: relayedBy == nil ? ep : nil, now: now) else { return }
        var p = peers[key] ?? Peer(key: key, source: relayedBy == nil ? (ep.isPrivate ? "lan" : (probes[ep]?.source ?? "seed")) : "relay", firstSeen: now)
        // A monitor that answers once its cap is full isn't linked to.
        if !p.linked, h.card.role == .observer, card.role != .observer, linkedPeers.filter(\.isObserver).count >= observerCap { return }
        if !p.linked, h.card.role != .observer, !hasRoom(for: relayedBy == nil ? ep : nil) { return }
        p.greetedAt = env.time
        adoptCard(h, into: &p)
        p.relays = h.relays
        p.channel = h.channel
        if let pos = h.position { p.position = pos }
        if let x = p.exchange, p.exchangeSent, x.publicKey != sent.exchange.publicKey {
            // Two of our greetings crossed: this answers one sent before we knew who was there, and the peer has had
            // the session's own exchange from us too. It may hold either secret, so greet it again with the
            // session's, and link on that answer.
            merge(relayedBy == nil && !p.linked ? [ep] : [], into: &p, fromLAN: ep.isPrivate)
            peers[key] = p
            if !p.linked { sendHello(toPeer: key) }
            return
        }
        let mine = sent.exchange
        p.exchange = mine
        p.exchangeSent = true
        guard let secret = secret(for: p, theirs: h.exchange, mine: mine) else { return }
        merge((relayedBy == nil ? [ep] : []) + h.addresses, into: &p, fromLAN: relayedBy == nil && ep.isPrivate)
        if !(p.linked && p.theirExchange == h.exchange && p.secretMine == mine.publicKey) {
            install(secret, mine: mine.publicKey, theirs: h.exchange,
                    link: Handshake.linkID(salt: h.linkSalt, receiver: key, sender: identity.publicKey), into: &p)
        }
        let wasLinked = p.linked
        if !wasLinked { p.linkedAt = now }
        p.linked = true
        p.attempts = 0
        p.lastHeard = now
        if relayedBy == nil {
            heard(from: ep, &p, isNew: !wasLinked, now: now)
        } else if let r = relayedBy, !p.endpointProved || !wasLinked {
            p.relay = r
            noteVia(r, for: &p)
        }
        setLinked(key, true)
        if let seen = h.seen, relayedBy == nil { noteSeen(seen, by: key) }
        linkIndex[linkID(from: key)] = key
        peers[key] = p
        noteTiming(key, echo: h.echo, theirTime: env.time)
        if !wasLinked, p.relay != nil {
            trimRelayed()
            guard peers[key]?.linked == true else { return }
        }
        // Our first link packet is what proves us to them (at an address of theirs that's yet to be proved, the number
        // it's asked to echo).
        challenge(key, now: now)
        sendPing(key)
        welcome(key)
    }

    // MARK: Where a peer is

    /// A genuine packet came straight from `ep`. If that's where the link is, all's well. If not, the peer may have moved,
    /// or may be writing someone else's address on its packets: `ep` has to echo a number first (`challenge`, sent once the
    /// caller has stored `p`), and the link stays as it is until it does. `isNew`: the link is being made.
    ///
    /// When a peer is reachable both ways, IPv6 is kept while it's alive (no address translation in the path); IPv4 takes
    /// over if IPv6 goes quiet.
    func heard(from ep: Endpoint, _ p: inout Peer, isNew: Bool, now: Double) {
        probes[ep] = nil
        if isNew { p.relay = nil }
        if movesUnproved || actAsVersion09 { return move(&p, to: ep, now: now) }
        if p.endpointProved, p.endpoint == ep || keepsIPv6(p, over: ep, now: now) {
            if !ep.isV4 { p.lastDirect6 = now }
            p.relay = nil
            p.lastDirect = now
            return
        }
        // Nowhere proved yet: this is the best guess (and gets nothing but pings until it's proved).
        if !p.endpointProved { p.endpoint = ep }
        guard p.proving[ep] == nil else { return }
        if p.proving.count >= 4, let oldest = p.proving.min(by: { $0.value.sentAt < $1.value.sentAt })?.key { p.proving[oldest] = nil }
        p.proving[ep] = Challenge()
    }

    private func keepsIPv6(_ p: Peer, over ep: Endpoint, now: Double) -> Bool {
        guard ep.isV4, let held = p.endpoint, !held.isV4 else { return false }
        return now - p.lastDirect6 < 15
    }

    private func move(_ p: inout Peer, to ep: Endpoint, now: Double) {
        if !ep.isV4 { p.lastDirect6 = now }
        if !(p.endpointProved && keepsIPv6(p, over: ep, now: now)) { p.endpoint = ep }
        p.endpointProved = true
        p.relay = nil
        p.lastDirect = now
        p.lan = p.endpoint?.isPrivate ?? false
    }

    /// Sends the addresses a peer has yet to prove their numbers to echo: at once, then each second a few times. (A
    /// packet from one that was given up on starts it again.)
    func challenge(_ key: Data, now: Double) {
        guard let p = peers[key], !p.proving.isEmpty else { return }
        for (ep, c) in p.proving where now - c.sentAt >= 1 {
            guard c.tries < 6 else {
                peers[key]!.proving[ep] = nil
                continue
            }
            peers[key]!.proving[ep]!.tries += 1
            peers[key]!.proving[ep]!.sentAt = now
            var w = ByteWriter(capacity: 8)
            w.u64(c.nonce)
            sendPath(.ping, w.data, to: key, at: ep)
        }
    }

    /// Whether a PONG's echo is the number sent to one of the peer's new addresses (rather than a ping's clock). If so
    /// the peer is there, whichever way the answer came, and the link moves.
    func proves(_ echo: UInt64, _ key: Data) -> Bool {
        guard var p = peers[key], p.linked, let ep = p.proving.first(where: { $0.value.nonce == echo })?.key else { return false }
        p.proving[ep] = nil
        move(&p, to: ep, now: clock())
        peers[key] = p
        welcome(key)
        return true
    }

    /// What a new link gets as soon as there's a proved way to send it: our card, which our greetings withheld, and the
    /// peers near it. (The card again if it may have lost it.)
    private func welcome(_ key: Data) {
        guard let p = peers[key], p.isReached else { return }
        if !p.welcomed {
            // The app hears of the link now, when anything it sends the peer will go.
            peers[key]!.welcomed = true
            onEvent?(.joined(key))
            introduceNeighbours(to: key)
            // Whoever greeted has timed the other's clock by our WELCOME. We time theirs now: while both ride there's always
            // something to send, and so never a ping.
            if p.offset == nil { sendPing(key) }
        }
        if !p.cardSent { sendCard(to: key) }
    }

    /// Tells a peer whose first link packet found no room that there's none: it counts itself linked already, from our
    /// WELCOME, and would otherwise wait half a minute to find out.
    private func turnAway(_ key: Data, at ep: Endpoint, relayedBy: Data?) {
        if let r = relayedBy {
            peers[key]?.relay = r
            sendLink(.bye, Data(), to: key)
        } else {
            sendPath(.bye, Data(), to: key, at: ep)
        }
        forget(key)
    }

    // MARK: Pings

    func sendPing(_ key: Data) {
        var w = ByteWriter(capacity: 8)
        w.u64(wallMs)
        sendLink(.ping, w.data, to: key)
    }

    // MARK: Link packets

    func receiveLink(_ frame: Wire.LinkFrame, from ep: Endpoint, relayedBy: Data?) {
        guard let key = linkIndex[frame.link], var p = peers[key] else { return }
        if let s = p.secret, frame.isGenuine(s) {
            // The usual case.
        } else if let pending = p.pending, frame.isGenuine(pending.secret) {
            // The peer did restart (or began a new session): the new secret is the live one, and it may have lost
            // our card.
            p.secret = pending.secret
            p.secretMine = pending.mine
            p.theirExchange = pending.exchange
            p.theirLink = pending.link
            p.pending = nil
            p.window = ReplayWindow()
            p.presence = nil
            p.presenceCounter = 0
            p.cardSent = false
        } else {
            return
        }
        guard p.window.accept(frame.counter) else { return }
        let now = clock()
        guard admitLinkPacket(from: key, kind: frame.kind, payload: frame.payload, now: now) else { return }
        let wasLinked = p.linked
        // Many greetings can be answered before any of them is proved: the room is counted again now.
        if !wasLinked, !p.isObserver, !hasRoom(for: relayedBy == nil ? ep : nil) { return turnAway(key, at: ep, relayedBy: relayedBy) }
        if relayedBy == nil {
            heard(from: ep, &p, isNew: !wasLinked, now: now)
        } else if let r = relayedBy, !p.endpointProved || now - p.lastDirect > 12 {
            p.relay = r
        }
        p.lastHeard = now
        if !wasLinked {
            p.linked = true
            p.linkedAt = now
            p.attempts = 0
            merge(p.claimed, into: &p)
            p.claimed = []
        }
        peers[key] = p
        setLinked(key, true)
        if !wasLinked, p.relay != nil {
            trimRelayed()
            guard peers[key]?.linked == true else { return }
        }
        challenge(key, now: now)
        welcome(key)
        handleLink(frame.kind, payload: frame.payload, counter: frame.counter, from: key, endpoint: ep, relayedBy: relayedBy)
    }

    func noteTiming(_ key: Data, echo: UInt64, theirTime: UInt64) {
        guard var p = peers[key] else { return }
        let nowMs = wallMs
        guard echo > 0, nowMs >= echo, nowMs - echo < 10_000 else { return }
        let rtt = Double(nowMs - echo) / 1000
        p.rtt = p.rtt.map { $0 * 0.7 + rtt * 0.3 } ?? rtt
        let offset = (Double(theirTime) - (Double(echo) + Double(nowMs - echo) / 2)) / 1000
        p.offset = p.offset.map { $0 * 0.8 + offset * 0.2 } ?? offset
        peers[key] = p
    }

    /// Ends a link (they said goodbye, went quiet, or we're over budget). With `wanted`, we'll try to link again.
    /// The session is over: the next one has a key exchange of its own.
    func unlink(_ key: Data, wanted: Bool) {
        guard var p = peers[key] else { return }
        let was = p.linked, wasTold = p.welcomed
        p.linked = false
        p.wanted = wanted
        p.relay = nil
        p.failedRelays = []
        p.presence = nil
        p.attempts = 0
        p.introduced = false
        p.nextTry = clock() + 2
        if !p.endpointProved { p.endpoint = nil }
        p.endpointProved = false
        p.proving = [:]
        p.welcomed = false
        if was {
            // The session's secret goes with it: a late (or recorded) packet of the old session can't bring the link
            // back, only a new greeting can.
            p.exchange = nil
            p.exchangeSent = false
            p.secret = nil
            p.secretMine = nil
            p.theirExchange = nil
            p.pending = nil
            p.cardSent = false
        }
        peers[key] = p
        setLinked(key, false)
        if was, wasTold { onEvent?(.left(key)) }
        // Anyone we were reaching through this peer needs another way.
        for (k, q) in peers where q.relay == key { relayLost(k, relay: key) }
    }

    // MARK: Who to link to

    func tryProbes(_ now: Double) {
        let budget = card.role == .peer ? 8 : 40
        var sent = 0
        // Those waiting longest first, so that a list full of junk can't keep a real address waiting.
        for (ep, p) in probes.filter({ $0.value.next <= now }).sorted(by: { $0.value.next < $1.value.next }) {
            if sent >= budget { break }
            if p.attempts >= 8 { probes[ep] = nil; continue }
            guard sendHello(to: ep) else {
                // Held back: we've greeted too much of everyone lately (try again next tick), or only of this address.
                if defences.greetOutBudget.available(now: now) < 1 { break }
                continue
            }
            probes[ep]!.attempts += 1
            probes[ep]!.next = now + (p.attempts < 4 ? 1 : 3)
            sent += 1
        }
    }

    /// Decides which known peers to link to.
    /// - An observer or a relay node wants everyone.
    /// - A peer wants everyone near it on its channel (up to twice the usual number in a dense group), a couple of
    ///   relay-capable peers wherever they are (its way out when a direct link fails), and a few others elsewhere to
    ///   keep the network in one piece.
    /// - Observers beyond their own cap are let go, newest first.
    func chooseWanted(_ now: Double) {
        let linked = linkedPeers
        countLearned()
        if card.role != .observer {
            let watching = linked.filter(\.isObserver)
            if watching.count > observerCap {
                for p in watching.sorted(by: { $0.linkedAt > $1.linkedAt }).prefix(watching.count - observerCap) {
                    sendLink(.bye, Data(), to: p.key)
                    unlink(p.key, wanted: false)
                }
            }
        }
        if card.role != .peer {
            let room = card.role == .observer ? 5000 : config.maxLinks
            // A relay node over its limit (a card that changed its role after linking): the newest go.
            if card.role == .relay, linked.count > room + observerCap {
                for p in linked.sorted(by: { $0.linkedAt > $1.linkedAt }).prefix(linked.count - room - observerCap) {
                    sendLink(.bye, Data(), to: p.key)
                    unlink(p.key, wanted: false)
                }
            }
            for k in peers.keys where !(peers[k]!.linked) { peers[k]!.wanted = linked.count < room }
            return
        }
        let cap = config.maxLinks * 2
        var anchors = linked.filter { $0.relays && $0.isDirect }.count
        var others = linked.filter { !(channel > 0 && $0.channel == channel) }.count
        for k in peers.keys {
            guard let p = peers[k], !p.linked else { continue }
            if p.isObserver {
                // A monitor links to us if it wants to (and there's room); we never go after one.
                peers[k]!.wanted = false
            } else if isNear(p) {
                peers[k]!.wanted = linked.count < cap
            } else if p.relays, anchors < config.anchors {
                peers[k]!.wanted = true
                anchors += 1
            } else {
                let want = others < 10 && linked.count < config.maxLinks
                peers[k]!.wanted = want
                if want { others += 1 }
            }
        }
        // Over budget: let go of links elsewhere first (keeping the anchors), then the farthest peers on the channel.
        guard linked.count > config.maxLinks + 6 else { return }
        var keepAnchors = config.anchors
        let far = linked.filter { p in
            if p.isObserver || isNear(p) { return false }
            if p.relays, p.isDirect, keepAnchors > 0 { keepAnchors -= 1; return false }
            return true
        }.sorted { score($0, now) < score($1, now) }
        var drop = Array(far.prefix(max(0, min(far.count - 8, linked.count - config.maxLinks))))
        if linked.count - drop.count > cap {
            let dropped = Set(drop.map(\.key))
            let near = linked.filter { !$0.isObserver && !dropped.contains($0.key) }.sorted { score($0, now) < score($1, now) }
            drop += near.prefix(linked.count - drop.count - cap)
        }
        for p in drop {
            sendLink(.bye, Data(), to: p.key)
            unlink(p.key, wanted: false)
        }
    }

    private func score(_ p: Peer, _ now: Double) -> Double {
        if channel > 0, p.channel == channel { return 10_000 - Double(gap(to: p.position)) }
        return -(now - p.lastHeard)
    }

    /// Keeps links alive, notices dead ones, and works at the links we want but don't have: greet, then ask a
    /// mutual peer to introduce us (so both sides send at once and open each other's firewalls), then go through
    /// a relay.
    func maintain(_ now: Double) {
        // The links we hold through relays, worked out once a pass (not once per peer that might want another).
        var relayedNow: [Peer]?
        // Peers we aren't linked to can be thousands, and nothing about them is due more often than each second.
        let all = now - lastWide >= 0.25
        if all { lastWide = now }
        for key in all ? Array(peers.keys) : Array(linkedKeys) {
            guard var p = peers[key] else { continue }
            work.peers += 1
            if p.linked {
                if now - p.lastHeard > 30 {
                    unlink(key, wanted: p.wanted)
                    continue
                }
                // Quiet links get a ping: it measures the round trip and keeps firewalls open.
                if now - p.lastSent > 9 {
                    sendPing(key)
                    p = peers[key] ?? p
                }
                if !p.proving.isEmpty {
                    challenge(key, now: now)
                    p = peers[key] ?? p
                }
                // Its packets come, but it has never echoed anything sent to where they say they're from.
                if !p.isReached, now - p.linkedAt > 15 {
                    sendLink(.bye, Data(), to: key)
                    unlink(key, wanted: false)
                    continue
                }
                // A direct link gone silent (the peer changed network, or a router forgot us): greet it afresh and
                // have a mutual peer introduce us again; if that hasn't worked a few seconds on, carry on through a
                // relay rather than lose the link.
                if p.relay == nil, now - p.lastHeard > 12, now - p.lastRepair > 5 {
                    p.lastRepair = now
                    let mutual = p.via.filter { peers[$0]?.isDirect == true }
                    if now - p.lastHeard > 18 { p.relay = pickRelay(for: p, among: mutual) }
                    peers[key] = p
                    sendHello(toPeer: key)
                    if let intro = mutual.first { sendLink(.introduce, key, to: intro) }
                    continue
                }
                // Linked over IPv4 when both of us have IPv6: greet its IPv6 address, and the link moves there.
                if p.relay == nil, p.endpoint?.isV4 == true, transport.reach.ipv6, now - p.lastUpgradeTry > 20, p.attempts < 3,
                   let v6 = p.candidates.first(where: { !$0.isV4 && $0.isGlobal }) {
                    p.lastUpgradeTry = now
                    p.attempts += 1
                    peers[key] = p
                    sendHello(to: v6, peer: key)
                }
                // A relayed link keeps trying to become a direct one: a few times soon, then now and then.
                if p.relay != nil, now - p.lastUpgradeTry > (p.attempts < 6 ? 10 : 90) {
                    p.lastUpgradeTry = now
                    p.attempts += 1
                    peers[key] = p
                    for ep in p.candidates.filter({ transport.reach.canReach($0) }).prefix(4) { sendHello(to: ep, peer: key) }
                    if let intro = p.via.first(where: { peers[$0]?.isDirect == true }) { sendLink(.introduce, key, to: intro) }
                }
            } else if p.wanted, now >= p.nextTry, p.linkedAt > 0 || !p.via.isEmpty {
                // (Not a peer known only from its own greeting: it has our answer, and greets again if it wants us.)
                guard p.attempts < 10 else {
                    p.wanted = false
                    p.attempts = 0
                    p.failedRelays = []
                    peers[key] = p
                    continue
                }
                p.attempts += 1
                p.nextTry = now + (p.attempts < 5 ? 1 : 3)
                let mutual = p.via.filter { peers[$0]?.isDirect == true }
                // Second try: have a mutual peer tell them to greet us, so both sides send at once.
                if p.attempts == 2, !p.introduced, let intro = mutual.first {
                    p.introduced = true
                    sendLink(.introduce, key, to: intro)
                }
                // Third try on: also greet through a relay (if we can afford another relayed link). A direct answer,
                // if one comes, wins.
                if p.attempts >= 3, p.relay == nil {
                    if relayedNow == nil { work.relayedScans += 1 }
                    let relayed = relayedNow ?? linkedPeers.filter { $0.relay != nil }
                    relayedNow = relayed
                    if mayRelay(to: p, relayed: relayed) {
                        p.relay = pickRelay(for: p, among: mutual)
                        if p.relay != nil { relayedNow = nil }
                    }
                }
                peers[key] = p
                sendHello(toPeer: key)
            } else if !p.linked, now - max(p.lastHeard, p.firstSeen) > 600 {
                forget(key)
            }
        }
    }

    /// The network changed under us (Wi-Fi to mobile data, say): what peers told us about our address is stale, and
    /// every link needs re-opening from the new address. Greeting each linked peer does it: their answer comes to
    /// the new address, and our next link packet moves the link there.
    func reachChanged(_ reach: NetworkReach) {
        guard running else { return }
        selfSeen = SeenAddresses()
        leases = [:]
        unsolicitedAt = nil
        localCache.at = -1e9
        lan?.refresh()
        restartDHT()
        let linked = linkedPeers
        // Peers the internet can reach hear from the new address straight away, and so learn it.
        for p in linked { sendHello(toPeer: p.key) }
        // The rest sit behind routers that only let in addresses they've sent to, and they don't know the new
        // one. A mutual peer tells them, they greet it, and that opens the way back in.
        for p in linked {
            if let intro = p.via.first(where: { peers[$0]?.isDirect == true && $0 != p.key }) { sendLink(.introduce, p.key, to: intro) }
        }
    }
}

/// The greetings a node has sent in the last half minute: each one's time, where it went (nil: through a relay),
/// the key exchange it carried, and the peer it was for. A WELCOME or a cookie must answer one of them from where
/// it went (the same host: a router may answer from another port), and each is used once. So nobody can have us
/// greet an address we didn't greet ourselves, and a recorded WELCOME played back is nothing.
struct HelloLog {
    struct Sent {
        var at: Double
        var exchange: LinkExchange
        var peer: Data?
    }

    static let lifetime = 30.0
    private var byTime: [UInt64: [Endpoint?: Sent]] = [:]

    mutating func note(time: UInt64, to ep: Endpoint?, exchange: LinkExchange, peer: Data?, now: Double) {
        byTime[time, default: [:]][ep] = Sent(at: now, exchange: exchange, peer: peer)
    }

    /// Where the greeting stamped `time` that a packet from `ep` answers went: `ep` itself, or another port on the
    /// same host. Nil if there's none, or it's too old.
    private func match(_ time: UInt64, from ep: Endpoint?, now: Double) -> Endpoint?? {
        guard let sent = byTime[time] else { return nil }
        if let s = sent[ep], now - s.at < Self.lifetime { return .some(ep) }
        guard let ep else { return nil }
        for (to, s) in sent where to?.site == ep.site && now - s.at < Self.lifetime { return .some(to) }
        return nil
    }

    func contains(_ time: UInt64, from ep: Endpoint?, now: Double) -> Bool { match(time, from: ep, now: now) != nil }

    /// The greeting a packet from `ep` answers, taken out of the log.
    mutating func take(_ time: UInt64, from ep: Endpoint?, now: Double) -> Sent? {
        guard let to = match(time, from: ep, now: now), let s = byTime[time]?[to] else { return nil }
        byTime[time]![to] = nil
        if byTime[time]!.isEmpty { byTime[time] = nil }
        return s
    }

    mutating func prune(now: Double) {
        byTime = byTime.compactMapValues { sent in
            let live = sent.filter { now - $0.value.at < Self.lifetime }
            return live.isEmpty ? nil : live
        }
    }

    var count: Int { byTime.values.reduce(0) { $0 + $1.count } }
}
