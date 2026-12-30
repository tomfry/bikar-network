import Foundation

// What the node can tell about itself and the network it's on: the picture the app polls, and a plain verdict
// (`NetHealth`) for when riding with others isn't working and the user deserves to know why.
extension MeshNode {
    /// The furthest a peer's clock may be from ours and still count towards the network's time, in seconds. Clocks
    /// set automatically agree to well under a second; ten minutes leaves room for one set by hand.
    static let maxClockOffset: Double = 600

    /// What to add to our clock to get the network's: the median of everyone's clocks, our own (0) among them, halfway
    /// between the middle two when there's an even number. So everyone linked to the same peers comes to the same time,
    /// whoever's clock is wrong, and two alone meet halfway. `peers`: their clocks minus ours.
    static func networkOffset(_ peers: [Double]) -> Double {
        let all = (peers + [0]).sorted()
        let mid = all.count / 2
        return all.count % 2 == 1 ? all[mid] : (all[mid - 1] + all[mid]) / 2
    }

    /// The kind of address translation in front of us, from what peers say they see. Two peers that see the
    /// same address mean one public port for everyone; different ports mean a port per destination.
    var natKind: NATKind {
        let reports = selfSeen.counts.filter { $0.key.isV4 }
        let reporters = reports.values.reduce(0, +)
        if let at = unsolicitedAt, clock() - at < 900 { return .open }
        guard reporters >= 2 else { return .unknown }
        if reports.count == 1 { return .easy }
        // More than one address reported. A strict network shows a different port to nearly everyone; an ordinary
        // one that has just changed address (or one odd report) still has most reporters agreeing.
        let most = reports.values.max() ?? 0
        return Double(most) >= Double(reporters) * 0.7 ? .easy : .strict
    }

    var health: NetHealth {
        var h = NetHealth()
        let reach = transport.reach
        let linked = linkedPeers
        h.ipv4 = reach.ipv4
        h.ipv6 = reach.ipv6
        h.gateway = !reach.ipv4 && reach.nat64 != nil
        h.nat = natKind
        h.directLinks = linked.filter { $0.relay == nil }.count
        h.relayedLinks = linked.count - h.directLinks
        h.anchors = linked.filter { $0.relays && $0.isDirect }.count
        h.dht = (dht4?.stats.responses ?? 0) + (dht6?.stats.responses ?? 0) > 0
        h.relaying = clock() - lastRelayAt < 10
        // Wanting relays and finding every one full: riders we can't reach directly, and no live seat anywhere.
        let now = clock()
        let needsRelay = h.nat == .strict || peers.values.contains { $0.wanted && !$0.linked && $0.attempts >= 3 }
        h.noRelayFree = needsRelay && leases.values.contains { $0.isRefused(now) } && !leases.values.contains { $0.isLive(now) }
        let up = clock() - startedAt
        if !running {
            h.state = .stopped
        } else if !reach.online {
            h.state = .offline
        } else if !linked.isEmpty {
            h.state = .connected
        } else if up < 12 {
            h.state = .starting
        } else if !everHeard, up > 20 {
            // Twenty seconds of asking the DHT and greeting addresses, and not one packet back from the internet.
            h.state = .blocked
        } else {
            h.state = .searching
        }
        return h
    }

    func publishSnapshot(_ now: Double) {
        var s = MeshSnapshot()
        s.running = running
        s.network = config.network
        s.localPort = transport.port
        s.publicEndpoints = publicEndpoints
        s.dhtEnabled = dht4 != nil || dht6 != nil
        s.dht = dht4?.stats ?? MainlineDHT.Stats()
        s.dht6 = dht6?.stats ?? MainlineDHT.Stats()
        s.probes = probes.count
        s.bytesInPerSec = rates.bytesIn
        s.bytesOutPerSec = rates.bytesOut
        s.packetsInPerSec = rates.packetsIn
        s.packetsOutPerSec = rates.packetsOut
        s.relayedBytes = counters.relayed
        s.itemsHeld = store.count
        s.relay = relayStats
        s.relay.seats = seatCount
        s.relay.taken = seats.count
        s.relay.carriedBy = seats.mapValues(\.carried)
        s.defence = defences.stats
        s.health = health
        s.archive = archiveStatus(now)
        var offsets: [Double] = []
        for p in peers.values where p.card != nil && (p.linked || now - p.lastHeard < 60) {
            if p.linked {
                s.linked += 1
                // A clock further out than any set automatically is left out of the median: a peer can say its time is
                // anything, and with one or two links its word would be the network's time (a clock years out would
                // overflow the app's millisecond stamps). Observers are left out too: they don't ride, and anyone can
                // link as one.
                if let o = p.offset, abs(o) <= Self.maxClockOffset, !p.isObserver { offsets.append(o) }
            }
            s.peers.append(MeshPeer(key: p.key, card: p.card, presence: p.presence, presenceAge: p.presence == nil ? .infinity : now - p.presenceAt,
                                    channel: p.channel, position: p.position, linked: p.linked, linkedFor: p.linked ? now - p.linkedAt : 0,
                                    viaRelay: p.relay != nil, relay: p.relay, onLAN: p.lan,
                                    relays: p.relays, endpoint: p.endpoint, rtt: p.rtt, clockOffset: p.offset,
                                    lastHeardAge: now - p.lastHeard, source: p.source, archives: p.archives,
                                    reaches: p.reaches.isEmpty ? [] : p.reaches.compactMap { now - $0.value < Self.reachAge ? $0.key : nil }))
        }
        s.clockOffset = Self.networkOffset(offsets)
        snapshotBox.withLock { $0 = s }
    }
}
