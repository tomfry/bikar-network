import Foundation

// Relaying: carrying packets between two peers who can't reach each other directly.
//
// Some networks (many mobile and office ones) give a device a different public port for every address it talks
// to, so the usual trick of both sides sending at once can't work. Such a peer can still link to anyone the
// internet can reach unasked, and through one of those to everyone else:
//
//   A → R   RELAY    [B's key][a packet for B]
//   R → B   RELAYED  [A's key][the same packet]
//
// The packet inside is an ordinary one between A and B (a greeting, or a link packet coded with their own
// secret), so the relay can't read it as anything else or alter it. A relay is always a peer both ends are
// linked to directly; packets never go through two.
//
// A relay's capacity is rationed in seats (`RelaySeat`), so that it serves a known number of peers well:
//
//   A → R   RELAYREQUEST                       "carry for me"
//   R → A   RELAYGRANT [allowance][seconds]    or RELAYDENIED when every seat is taken
//
// - A packet is paid for from its sender's seat. A sender without one rides on the seat of the peer it's for only
//   to answer it: a greeting (one a second), or anything once the seat holder has sent to it in the last minute.
//   So a peer on a strict network asks for one seat and its neighbours' replies come through on it, and nobody can
//   spend a seat by sending its holder what it never asked for.
// - When all are taken, a peer that asks gets one that's carrying nothing, if there is one, or one from an address
//   that holds more than half of them (`seatToFree`). Whoever had it is told, as if it had asked and found none.
// - Seats are charged by the packet as well as by the byte, and each sender can only have so much carried on
//   others' seats.
// - A peer with a seat asks again before it runs out. A relay that's full says so at once, and the peer tries the
//   next relay it knows; if none has room, its health says so (`NetHealth.noRelayFree`).
// - Peers on ordinary networks never need a seat: they link directly, and a full relay still introduces them.
// - Peers reached through a relay are sent position updates half as often, and only a limited number of such
//   links are kept (`MeshConfig.maxRelayedLinks`), so each seat goes further.
extension MeshNode {
    /// How many peers this node carries at once.
    var seatCount: Int { willRelay && config.relayAllowance > 0 ? relayBudget / config.relayAllowance : 0 }

    // MARK: As a peer that needs carrying

    /// Wraps a packet for `target` and hands it to `relay`. False if the relay isn't a direct link of ours.
    @discardableResult
    func sendViaRelay(_ packet: Data, target: Data, relay: Data) -> Bool {
        guard let r = peers[relay], r.isDirect, r.secret != nil else { return false }
        return sendLink(.relay, target + packet, to: relay)
    }

    /// The best peer to carry our packets to `p`: one that says it's linked to it and that we reach directly,
    /// preferring peers that offer to relay, then the quickest. Ones that have failed or are full are left out.
    func pickRelay(for p: Peer, among mutual: [Data]? = nil) -> Data? {
        let now = clock()
        let options = (mutual ?? p.via.filter { peers[$0]?.isDirect == true })
            .filter { !p.failedRelays.contains($0) && !(leases[$0]?.isRefused(now) ?? false) }
        return options.min { a, b in
            let pa = peers[a], pb = peers[b]
            if (pa?.relays ?? false) != (pb?.relays ?? false) { return pa?.relays ?? false }
            return (pa?.rtt ?? 9) < (pb?.rtt ?? 9)
        }
    }

    /// Whether another relayed link may be made: under the limit, or this peer is nearer than one we already
    /// reach through a relay (which will be let go). `relayed`: the links held through relays now.
    func mayRelay(to p: Peer, relayed: [Peer]) -> Bool {
        if relayed.count < config.maxRelayedLinks { return true }
        guard isNear(p) else { return false }
        return relayed.contains { !isNear($0) || gap(to: $0.position) > gap(to: p.position) }
    }

    /// Asks a relay for a seat, or to keep the one we have. Not more than once every few seconds, and not while it
    /// has just said it's full.
    func askForSeat(_ relay: Data, now: Double) {
        var lease = leases[relay] ?? RelayLease()
        guard !lease.isRefused(now), now - lease.askedAt > 4, peers[relay]?.isDirect == true else { return }
        lease.askedAt = now
        leases[relay] = lease
        sendLink(.relayRequest, Data(), to: relay)
    }

    /// Every couple of seconds: keep the seats we rely on, give up the ones we don't, and (as a relay) clear out
    /// seats nobody has asked to keep.
    ///
    /// Who asks for a seat: the peer on the strict network. Its seat pays for both directions, so the ordinary peers
    /// it talks to through the relay never need one. A peer that knows it's on a strict network asks the relays it
    /// uses (and the relay-capable peers it's linked to, ahead of need). A peer that doesn't know, or isn't, asks
    /// only after a relay has kept saying that neither end had a seat (see `receiveRelayFailed`).
    func relayUpkeep(_ now: Double) {
        let inUse = Set(peers.values.compactMap { $0.linked || $0.wanted ? $0.relay : nil })
        var needed: Set<Data> = []
        if natKind == .strict {
            needed = inUse
            for p in peers.values where p.isDirect && p.relays && needed.count < max(config.anchors, 1) { needed.insert(p.key) }
        }
        for (relay, lease) in leases where lease.wanted && inUse.contains(relay) { needed.insert(relay) }
        for relay in needed {
            let lease = leases[relay] ?? RelayLease()
            if !lease.granted || lease.until - now < RelaySeat.lifetime / 2 { askForSeat(relay, now: now) }
        }
        // A relay we no longer use or hear from is forgotten (and its seat, unasked for, lapses at its end).
        for (relay, lease) in leases where !needed.contains(relay) && !lease.isRefused(now) && now - max(lease.askedAt, lease.heardAt) > 30 {
            leases[relay] = nil
        }

        for (key, seat) in seats where seat.isExpired(now: now) || peers[key]?.isDirect != true { seats[key] = nil }
        lastRefusalSent = lastRefusalSent.filter { now - $0.value < 10 }
        // The relayed peers nearest us get the fuller rate of position updates.
        let relayed = peers.values.filter { $0.linked && $0.relay != nil && isNear($0, within: 400) }
            .sorted { gap(to: $0.position) < gap(to: $1.position) }
        nearRelayed = Set(relayed.prefix(12).map(\.key))
        trimRelayed()
    }

    /// Over the limit on relayed links: lets the farthest go. Done as each is made, and every couple of seconds for direct
    /// links that have had to fall back on a relay.
    func trimRelayed() {
        let all = linkedPeers.filter { $0.relay != nil }
        guard all.count > config.maxRelayedLinks else { return }
        let farthest = all.sorted { (isNear($0) ? gap(to: $0.position) : .infinity) > (isNear($1) ? gap(to: $1.position) : .infinity) }
        for p in farthest.prefix(all.count - config.maxRelayedLinks) {
            sendLink(.bye, Data(), to: p.key)
            unlink(p.key, wanted: false)
        }
    }

    func receiveRelayGrant(_ payload: Data, from key: Data) {
        var r = ByteReader(payload)
        guard r.u32() != nil, let seconds = r.u16() else { return }
        var lease = leases[key] ?? RelayLease()
        lease.granted = true
        lease.heardAt = clock()
        lease.unseated = 0
        lease.until = clock() + Double(seconds)
        lease.refusedUntil = -1e9
        leases[key] = lease
    }

    /// The relay is full. Anything we were sending through it needs another way; we'll ask it again in a minute.
    func receiveRelayDenied(from key: Data) {
        var lease = leases[key] ?? RelayLease()
        lease.granted = false
        lease.refusedUntil = clock() + 60
        leases[key] = lease
        for (target, p) in peers where p.relay == key { relayLost(target, relay: key) }
    }

    /// A relay didn't carry a packet of ours, and says why.
    func receiveRelayFailed(_ payload: Data, from key: Data) {
        guard payload.count >= 33, let reason = RelayRefusal(rawValue: payload[payload.startIndex + 32]) else { return }
        let target = Data(payload.prefix(32))
        switch reason {
        case .notLinked, .full:
            // That link can't go this way. Others through the same relay (to peers who do have seats) are untouched.
            relayLost(target, relay: key)
        case .noSeat:
            // Neither end has a seat there yet. On a strict network that's ours to get. Otherwise the other end is
            // probably about to: we ask only if it keeps not happening, and of the two of us the one whose key sorts
            // first waits less, so that a pair who can't tell which of them is the problem takes one seat, not two.
            var lease = leases[key] ?? RelayLease()
            lease.unseated += 1
            lease.heardAt = clock()
            let patience = identity.publicKey.lexicographicallyPrecedes(target) ? 3 : 7
            if natKind == .strict || lease.unseated >= patience { lease.wanted = true }
            leases[key] = lease
            if lease.wanted { askForSeat(key, now: clock()) }
        }
    }

    /// The relay we were using for a peer is no good: move to another, or accept the link is gone.
    func relayLost(_ target: Data, relay: Data) {
        guard var p = peers[target], p.relay == relay else { return }
        p.failedRelays.insert(relay)
        p.relay = pickRelay(for: p)
        peers[target] = p
        if p.relay != nil {
            // Greet through the new relay so the other side starts answering that way too.
            sendHello(toPeer: target)
        } else if p.linked, !p.endpointProved || clock() - p.lastDirect > 12 {
            unlink(target, wanted: true)
        }
    }

    // MARK: As a relay

    func receiveRelayRequest(from key: Data) {
        let now = clock()
        guard peers[key]?.isDirect == true else { return }
        if var seat = seats[key] {
            // Keeping a seat, unless the budget has been cut since and there are now too many.
            if seats.count > seatCount {
                seats[key] = nil
                relayStats.refused += 1
                sendLink(.relayDenied, Data([RelayRefusal.full.rawValue]), to: key)
                return
            }
            seat.renewedAt = now
            seats[key] = seat
        } else {
            if seats.count >= seatCount, let holder = seatToFree(for: key, now: now) {
                seats[holder] = nil
                sendLink(.relayDenied, Data([RelayRefusal.full.rawValue]), to: holder)
            }
            guard seats.count < seatCount else {
                relayStats.refused += 1
                sendLink(.relayDenied, Data([RelayRefusal.full.rawValue]), to: key)
                return
            }
            seats[key] = RelaySeat(allowance: Double(config.relayAllowance), now: now)
        }
        var w = ByteWriter(capacity: 6)
        w.u32(UInt32(config.relayAllowance))
        w.u16(UInt16(RelaySeat.lifetime))
        sendLink(.relayGrant, w.data, to: key)
    }

    /// With every seat taken, whose should go to `key`, if anyone's: the one that has carried nothing for longest (many
    /// ask ahead of need), if that's a minute or more; otherwise, where one address holds more than half the seats, the
    /// newest of those, for a peer from elsewhere. Riders on one mobile network do share an address, so that never stops
    /// anyone having a free seat, nor takes an address below half.
    private func seatToFree(for key: Data, now: Double) -> Data? {
        guard seats.count == seatCount else { return nil }
        func site(_ k: Data) -> Endpoint? { peers[k]?.endpoint?.area }
        let idle = seats.filter { now - $0.value.lastCarriedAt >= RelaySeat.idle }
        if let longest = idle.min(by: { $0.value.lastCarriedAt < $1.value.lastCarriedAt })?.key { return longest }
        let bySite = Dictionary(grouping: seats.keys, by: site)
        guard let most = bySite.max(by: { $0.value.count < $1.value.count }), most.value.count * 2 > seatCount,
              most.value.count >= (bySite[site(key)]?.count ?? 0) + 2 else { return nil }
        return most.value.max { (seats[$0]?.givenAt ?? 0) < (seats[$1]?.givenAt ?? 0) }
    }

    /// Whether a packet being carried matters more than the next position update: a greeting, or any link packet
    /// that isn't presence (the messages of a race, the catching-up, the pings that keep a link alive).
    static func isImportant(_ inner: Data) -> Bool {
        guard Wire.isLink(inner), inner.count > 2 else { return true }
        return inner[inner.startIndex + 2] != Wire.LinkKind.presence.rawValue
    }

    private func refuse(_ reason: RelayRefusal, target: Data, to key: Data) {
        // At most one refusal a second to each sender: a stream of packets we won't carry mustn't become a stream
        // of answers.
        let now = clock()
        guard now - (lastRefusalSent[key] ?? -1e9) > 1 else { return }
        lastRefusalSent[key] = now
        sendLink(.relayFailed, target + Data([reason.rawValue]), to: key)
    }

    /// A peer asks us to carry a packet to another.
    func receiveRelay(_ payload: Data, from key: Data, relayedBy: Data?) {
        // Only for a peer linked to us directly, and never a packet that's already been carried once.
        guard relayedBy == nil, payload.count > 32 + Wire.linkHeader, payload.count <= Wire.maxPacket + 200 else { return }
        let target = Data(payload.prefix(32)), inner = Data(payload.dropFirst(32))
        guard Self.isCarried(inner, from: key) else { return }
        guard willRelay, peers[target]?.isDirect == true else { return refuse(.notLinked, target: target, to: key) }
        let now = clock()
        // Paid for by the sender's seat. Without one, by the seat of the peer it's for, but only for what that peer
        // would want: a greeting (one a second from each sender to it), or a reply to someone it has sent to.
        let holder: Data
        if seats[key] != nil {
            holder = key
        } else if let seat = seats[target], Wire.isSigned(inner) ? defences.relayGreetings.take(key + target, now: now) : seat.hasSent(to: key, now: now) {
            guard defences.relayReplies.take(key, now: now) else {
                relayStats.dropped += 1
                return
            }
            holder = target
        } else {
            return refuse(seats.count < seatCount ? .noSeat : .full, target: target, to: key)
        }
        guard seats[holder]!.admit(bytes: inner.count, important: Self.isImportant(inner), now: now) else {
            relayStats.dropped += 1
            return
        }
        if holder == key { seats[key]!.noteSent(to: target, now: now) }
        counters.relayed += inner.count
        lastRelayAt = now
        sendLink(.relayed, key + inner, to: target)
    }

    /// Whether a packet is one a relay carries: a link packet (whose code only the peer it's for can check), or its
    /// sender's own greeting or answer to one.
    static func isCarried(_ inner: Data, from key: Data) -> Bool {
        if Wire.isLink(inner) { return true }
        guard let env = Wire.peek(inner) else { return false }
        return env.sender == key && (env.kind == .hello || env.kind == .welcome)
    }

    /// A packet from another peer, carried to us by this one.
    func receiveRelayed(_ payload: Data, from key: Data, endpoint ep: Endpoint, relayedBy: Data?) {
        guard relayedBy == nil, payload.count > 32 else { return }
        let source = Data(payload.prefix(32))
        guard source != identity.publicKey else { return }
        // The relay's word for who sent it is only a hint: the packet inside proves its own sender.
        if var p = peers[source] {
            noteVia(key, for: &p)
            peers[source] = p
        }
        dispatch(Data(payload.dropFirst(32)), from: ep, relayedBy: key)
    }
}
