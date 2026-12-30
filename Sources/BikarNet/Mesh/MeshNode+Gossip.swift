import Foundation

// Messages for the network: signed items that spread from peer to peer.
//
// A new item is flooded: sent to every linked peer it concerns, each of which passes it on once, for a few hops.
// That reaches a well-linked group in a fraction of a second. For the cases where it doesn't (packet loss, a peer
// with one link, a peer who joined late), durable items are also reconciled: every few seconds each node compares
// what it holds with a couple of its links and they fill each other's gaps (`GossipStore`).
extension MeshNode {
    /// Hops a new item may travel by flooding. Reconciliation carries durable items further. A frame saying more is
    /// treated as saying this: nobody can make an item travel further than the network would.
    static let floodHops: UInt8 = 3
    /// The largest signed item looked at at all, whatever its topic allows (`TopicRule`).
    static let maxItemPacket = 16 * 1024

    /// What an item's scope comes to here: what it claims, as far as its topic's rule allows.
    func effectiveScope(_ item: GossipItem) -> GossipItem.Scope { item.scope.intersection(config.topicRule(item.topic).scope) }

    /// An item as it travels: signed by `identity` at `time` (milliseconds since 1970). The node does this itself
    /// when it publishes; an app needs it only to keep the signed form of something it's about to publish.
    public static func sign(_ item: GossipItem, identity: Identity, time: UInt64) -> Data {
        Wire.seal(.item, payload: item.encoded(), identity: identity, time: time)
    }

    func originate(_ item: GossipItem) {
        guard running, item.body.count <= config.topicRule(item.topic).maxBody else { return }
        let time = wallMs
        let raw = Self.sign(item, identity: identity, time: time)
        let scope = effectiveScope(item)
        _ = store.insert(id: GossipStore.id(of: raw), raw: raw, channel: item.channel, everywhere: scope.contains(.everywhere),
                         durable: scope.contains(.durable), time: time, now: wall(), writer: identity.publicKey, copyOf: copyOf(item))
        flood(raw, item: item, hops: Self.floodHops, from: nil, writer: identity.publicKey)
    }

    /// An item this node signed earlier, published now as `originate` publishes one it signs (`publish(signed:)`).
    func originate(signed raw: Data) {
        guard running, raw.count <= Self.maxItemPacket, let env = Wire.peek(raw), env.kind == .item, env.sender == identity.publicKey,
              let item = GossipItem(env.payload), item.body.count <= config.topicRule(item.topic).maxBody, Wire.verify(env) else { return }
        let scope = effectiveScope(item)
        _ = store.insert(id: GossipStore.id(of: raw), raw: raw, channel: item.channel, everywhere: scope.contains(.everywhere),
                         durable: scope.contains(.durable), time: env.time, now: wall(), writer: identity.publicKey, copyOf: copyOf(item))
        flood(raw, item: item, hops: Self.floodHops, from: nil, writer: identity.publicKey)
    }

    /// What marks an item as a copy of others, where its topic keeps only one (`TopicRule.oneCopy`).
    private func copyOf(_ item: GossipItem) -> Data? {
        config.topicRule(item.topic).oneCopy ? (Data([item.topic, item.channel]) + item.body).sha256() : nil
    }

    /// Whether an item concerns a peer: everything concerns observers and relay nodes (who carry it onward),
    /// and a peer hears about its own channel and anything addressed to everyone (if its topic may be).
    private func concerns(_ item: GossipItem, _ p: Peer) -> Bool {
        effectiveScope(item).contains(.everywhere) || p.role != .peer || p.channel == item.channel
    }

    private func flood(_ raw: Data, item: GossipItem, hops: UInt8, from: Data?, writer: Data) {
        var frame = Data([hops])
        frame.append(raw)
        // Straight to the one it's for, if we're linked to them.
        if let to = item.to, peers[to]?.linked == true {
            sendLink(.gossip, frame, to: to)
            return
        }
        for p in peers.values where p.linked && p.key != from && p.key != writer && concerns(item, p) {
            sendLink(.gossip, frame, to: p.key)
        }
    }

    func forwardOnQueue(_ raw: Data, to key: Data?, hops: UInt8 = 0) {
        guard running, let env = Wire.open(raw), env.kind == .item, let item = GossipItem(env.payload) else { return }
        var frame = Data([min(hops, Self.floodHops)])
        frame.append(raw)
        if let key {
            sendLink(.gossip, frame, to: key)
        } else {
            // On this channel, or to every link for an item whose topic goes everywhere (a rating).
            let everywhere = effectiveScope(item).contains(.everywhere)
            for p in peers.values where p.linked && (everywhere || p.channel == channel || p.isObserver) && p.key != env.sender && concerns(item, p) {
                sendLink(.gossip, frame, to: p.key)
            }
        }
    }

    /// An item arrives from a link: deliver it once, keep it if it's durable, and pass it on while it has hops left.
    /// The cheap checks come before the signature (`+Guard`): one link, or one writer, can only ask so much of us.
    func receiveGossip(_ payload: Data, from key: Data) {
        let now = clock()
        guard let first = payload.first else { return penalise(key, 5, now: now) }
        let hops = min(first, Self.floodHops)
        let raw = Data(payload.dropFirst())
        // Bigger than any item could be: dropped unread. (Older versions pass on whatever they're given, so it isn't
        // held against the link.)
        guard raw.count <= Self.maxItemPacket else { return }
        let id = GossipStore.id(of: raw)
        // Seen before: no need to look again.
        guard !store.contains(id) else { return }
        // Honest peers check items before passing them on, so a malformed or forged one is the sender's doing.
        guard let env = Wire.peek(raw), env.kind == .item, let item = GossipItem(env.payload) else { return penalise(key, 20, now: now) }
        // A body bigger than its topic allows is dropped before its signature is checked.
        let rule = config.topicRule(item.topic)
        guard item.body.count <= rule.maxBody else {
            defences.stats.itemsRefused += 1
            return
        }
        guard env.sender != identity.publicKey, mayCheckItem(writer: env.sender, from: key, now: now) else { return }
        guard Wire.verify(env) else { return penalise(key, 50, now: now) }
        let scope = effectiveScope(item)
        // Not one the app takes (signed too long ago, say: somebody playing it back): dropped before it's charged to its
        // writer, and remembered, so that it isn't asked for again.
        if let accepts = rule.accepts, !accepts(item.body, wall() - Double(env.time) / 1000) {
            defences.stats.itemsRefused += 1
            store.refuse(id: id, channel: item.channel, everywhere: scope.contains(.everywhere), durable: scope.contains(.durable),
                         time: env.time, now: wall())
            return
        }
        guard chargeWriter(env.sender, time: env.time, now: now) else { return }
        guard store.insert(id: id, raw: raw, channel: item.channel, everywhere: scope.contains(.everywhere),
                           durable: scope.contains(.durable), time: env.time, now: wall(), writer: env.sender, copyOf: copyOf(item)) else { return }
        // An archive server keeps the ledger's topics it hears as gossip too (results from races it watched, laps,
        // ratings), through the same checks and intake budget as records offered to it.
        if archive.server, archive.policy?.topics.contains(item.topic) == true { archiveHeard(raw, from: key) }
        if let to = item.to {
            if to == identity.publicKey {
                onEvent?(.item(from: env.sender, item: item, time: env.time, raw: raw))
                return
            }
        } else {
            onEvent?(.item(from: env.sender, item: item, time: env.time, raw: raw))
        }
        if hops > 0 { flood(raw, item: item, hops: hops - 1, from: key, writer: env.sender) }
    }

    // MARK: Catching up

    /// Sends a couple of links a summary of the durable items we hold for a channel. A peer compares for its own
    /// channel; an observer or relay node, which has none, for the channel of whoever it's talking to.
    func reconcile() {
        let candidates: [Peer]
        if card.role == .peer {
            guard channel > 0 else { return }
            candidates = linkedPeers.filter { $0.channel == channel || $0.role == .relay }
        } else {
            candidates = linkedPeers.filter { $0.channel > 0 }
        }
        for p in candidates.shuffled().prefix(card.role == .peer ? 2 : 4) {
            let c = card.role == .peer ? channel : p.channel
            sendLink(.summary, GossipStore.encode(summary: store.summary(channel: c), channel: c), to: p.key)
        }
    }

    /// A peer's summary: for each bucket where we differ, tell them exactly what we hold there.
    func receiveSummary(_ payload: Data, from key: Data) {
        guard let (c, digests) = GossipStore.decodeSummary(payload) else { return }
        let now = clock()
        // Always starting with the newest ids strands everything beyond the first twelve packets.
        // Continue on the next summary, wrapping back to the newest after reaching the oldest difference.
        let buckets = store.differing(from: digests, channel: c)
        let next = peers[key]?.nextIDs
        peers[key]?.nextIDs = nil
        var start = 0, offset = 0
        if let next, next.channel == c, let i = buckets.firstIndex(where: { $0 <= next.bucket }) {
            start = i
            if buckets[i] == next.bucket { offset = next.range }
        }
        var packets = 0
        for (i, bucket) in buckets.dropFirst(start).enumerated() {
            if i == 6 || packets == 12 {
                peers[key]?.nextIDs = (c, bucket, 0)
                return
            }
            let ranges = store.ranges(in: bucket, channel: c)
            for j in ranges.indices.dropFirst(offset) {
                let ids = GossipStore.encode(ranges[j], channel: c)
                guard packets < 12, mayAnswer(key, bytes: ids.count, now: now) else {
                    peers[key]?.nextIDs = (c, bucket, j)
                    return
                }
                sendLink(.ids, ids, to: key)
                packets += 1
            }
            offset = 0
        }
    }

    /// What a peer holds in a stretch of a bucket: send what they lack, ask for what we lack.
    func receiveIDs(_ payload: Data, from key: Data) {
        guard let (c, range) = GossipStore.decodeRange(payload) else { return }
        let (send, want) = store.reconcile(range, channel: c)
        handOver(send.prefix(30), to: key)
        if !want.isEmpty { sendLink(.want, GossipStore.encode(wanted: want), to: key) }
    }

    func receiveWant(_ payload: Data, from key: Data) {
        // Each once, however often it's named; and the first 40 we do hold, or ones we've let go would stand in the way.
        var asked: Set<Data> = []
        handOver(GossipStore.decodeWanted(payload).filter { asked.insert($0).inserted && store.raw($0) != nil }.prefix(40), to: key)
    }

    /// Kept items, to a peer that lacks them, as far as the budget for answers goes.
    private func handOver(_ ids: some Sequence<Data>, to key: Data) {
        let now = clock()
        for id in ids {
            guard let raw = store.raw(id) else { continue }
            guard mayAnswer(key, bytes: raw.count, now: now) else { return }
            var frame = Data([0])
            frame.append(raw)
            sendLink(.gossip, frame, to: key)
        }
    }
}
